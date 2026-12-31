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

final class OneShotContinuityWriterBusy: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    var didFire: Bool {
        lock.withLock { fired }
    }

    func beforeCommit() throws {
        let shouldThrow = lock.withLock {
            defer { fired = true }
            return !fired
        }
        if shouldThrow { throw OverseerContinuityError.writerBusy }
    }
}

@MainActor
final class AgentSessionLinkRuntimeBridgeTests: XCTestCase {
    var laneIntentStores: [URL: AgentSessionOversightIntentStore] = [:]

    override func setUp() {
        super.setUp()
        GlobalSettingsStore.installApplicationModelIdentityPolicy()
    }

    /// The popover uses this editor and the bridge's payload-free readiness publisher.
    func makeSessionIDEditor(_ fixture: Fixture) -> AgentMonitorSessionIDEditor {
        let editor = AgentMonitorSessionIDEditor()
        editor.bind { raw in
            fixture.bridge.resolvePreview(
                observerSessionID: fixture.observer.sessionID,
                rawTargetSessionID: raw,
                existingOutboundTargetIDs: []
            )
        }
        return editor
    }

    func refreshSessionIDEditorForReadiness(_ fixture: Fixture, editor: AgentMonitorSessionIDEditor) async {
        let refreshed = expectation(description: "Readiness refreshes the editor")
        withObservationTracking {
            _ = editor.validationMessage
        } onChange: {
            DispatchQueue.main.async { refreshed.fulfill() }
        }
        fixture.bridge.noteCandidateReadinessChanged()
        await fulfillment(of: [refreshed], timeout: 2)
    }

    // MARK: - Fake host

    final class FakeEndpointHost: AgentSessionLinkEndpointHost {
        weak var promptViewModel: AgentModeViewModel?
        var beforeActivation: ((DomainAgentSessionLinkEndpointIdentity) async -> Void)?
        func agentSessionLinkWillActivate(_ endpoint: DomainAgentSessionLinkEndpointIdentity) async {
            await beforeActivation?(endpoint)
        }

        var candidates: [AgentSessionLinkEndpointCandidate] = [] {
            didSet {
                candidatesByEndpoint = Dictionary(candidates.map { ($0.domainEndpoint, $0) }, uniquingKeysWith: { first, _ in first })
                candidatesBySession = Dictionary(grouping: candidates, by: \.sessionID)
            }
        }

        private var candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:]
        private var candidatesBySession: [UUID: [AgentSessionLinkEndpointCandidate]] = [:]
        /// Optional live source for existence/eligibility contract witnesses; ordinary fixtures
        /// retain their indexed value lookups and operation-count semantics.
        var resolveCurrentCandidate: ((AgentSessionLinkEndpointCandidate) -> AgentSessionLinkEndpointCandidate?)?

        private func currentCandidate(_ candidate: AgentSessionLinkEndpointCandidate) -> AgentSessionLinkEndpointCandidate? {
            if let resolveCurrentCandidate { return resolveCurrentCandidate(candidate) }
            return candidate
        }

        var boundedCandidateVisits = 0
        var modelAvailabilityByWindow: [Int: AgentModelCatalog.AvailabilityContext] = [:]
        var beforeModelFence: (() async -> Void)?
        var afterModelFence: (() async -> Void)?
        var modelMutationCount = 0

        func agentSessionLinkModelAvailability(windowID: Int) -> AgentModelCatalog.AvailabilityContext {
            modelAvailabilityByWindow[windowID] ?? .current
        }

        func agentSessionLinkModelCandidate(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentSessionLinkEndpointCandidate? {
            candidates.first { $0.domainEndpoint == endpoint }
        }

        func agentSessionLinkPerformSetModel(
            to _: AgentSessionLinkEndpointCandidate, modelID: String,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            reauthorize: @MainActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkModelOutcome {
            await beforeModelFence?()
            let commit = await reauthorize()
            guard commit == .committed else { return .blocked(commit.refusal) }
            await afterModelFence?()
            guard liveness().permitsDelivery else { return .blocked(.endpointInvalidated) }
            modelMutationCount += 1
            return .accepted(.init(modelID: modelID, modelRaw: "test", reasoningEffortRaw: nil, changed: true))
        }

        var laneCandidate: AgentSessionLinkEndpointCandidate?
        var laneCreationOutcome: AgentSessionLaneHostCreationOutcome?
        var laneCreationCount = 0
        var lastLaneSelection: AgentSessionLanePolicy.RoleSelection?
        var beforeLaneCreationReturn: (() async -> Void)?
        var laneCreationHandler: (
            (Int, UUID, UUID, String?, AgentSessionLanePolicy.RoleSelection)
            async throws -> AgentSessionLaneHostCreationOutcome
        )?
        var laneProvenance: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:]
        var creatorLabelLookupCount = 0
        var creatorNameConsumers: [AgentModeViewModel] = []
        var creatorNameSnapshot: [UUID: String] = [:]
        /// Fires inside every creator-name publication, while the settle is still on the stack.
        /// Tests emulate the live re-entrant edge: a publish materializing bound sessions whose
        /// readiness signals used to nest another whole candidate settle.
        var onPublishCreatorNames: (() -> Void)?

        func agentSessionLinkPublishCreatorNames(_ names: [UUID: String]) {
            creatorNameSnapshot = names
            for consumer in creatorNameConsumers {
                consumer.agentSessionLinkPublishCreatorNames(names)
            }
            onPublishCreatorNames?()
        }

        func agentSessionLinkLaneCreatorLabel(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> String? {
            creatorLabelLookupCount += 1
            return "Fallback creator"
        }

        var hiddenBindingsBySessionID: [UUID: Int] = [:]
        var activeChildSessionIDsByParent: [UUID: Set<UUID>] = [:]
        var persistedActiveChildSessionIDsByParent: [UUID: Set<UUID>] = [:]
        var retirePreflightAllowed = true
        var retireCommitAllowed = true
        var beforeRetireCommit: (() async -> Void)?

        func agentSessionLinkCreateLane(
            destinationWindowID: Int,
            workspaceID: UUID,
            creatorSessionID: UUID,
            sessionName: String?,
            selection: AgentSessionLanePolicy.RoleSelection,
            workflow _: AgentWorkflowDefinition?
        ) async throws -> AgentSessionLaneHostCreationOutcome {
            laneCreationCount += 1
            lastLaneSelection = selection
            await beforeLaneCreationReturn?()
            if let laneCreationHandler {
                return try await laneCreationHandler(
                    destinationWindowID, workspaceID, creatorSessionID, sessionName, selection
                )
            }
            guard let laneCandidate, let laneCreationOutcome else {
                throw AgentSessionLaneHostUnavailable.unavailable
            }
            candidates.append(laneCandidate)
            laneProvenance[laneCandidate.domainEndpoint] = creatorSessionID
            return laneCreationOutcome
        }

        func agentSessionLinkRetireLane(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            commit: Bool,
            isStillRetirable: @escaping @MainActor () -> Bool
        ) async -> Bool {
            guard isStillRetirable() else { return false }
            if !commit {
                return retirePreflightAllowed
            }
            await beforeRetireCommit?()
            guard retireCommitAllowed, isStillRetirable() else { return false }
            candidates.removeAll { $0.domainEndpoint == endpoint }
            return true
        }

        var retireReadinessAllowed = true

        func agentSessionLinkRetirementReadiness(
            endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            retireReadinessAllowed && candidates.contains { $0.domainEndpoint == endpoint }
        }

        func agentSessionLinkLaneProvenance(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> UUID? {
            guard candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return nil }
            return laneProvenance[endpoint]
        }

        func agentSessionLinkWasCreatedBy(sessionID: UUID, creatorSessionID: UUID) -> Bool {
            laneProvenance.contains { $0.key.sessionID == sessionID && $0.value == creatorSessionID }
        }

        func agentSessionLinkRetirementBindingIsUnique(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
            candidates.count(where: { $0.sessionID == endpoint.sessionID })
                + hiddenBindingsBySessionID[endpoint.sessionID, default: 0] == 1
        }

        func agentSessionLinkClaimLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity) -> UUID? {
            UUID()
        }

        func agentSessionLinkReleaseLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity, claimID: UUID) {}

        func agentSessionLinkHasBlockingLiveLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
            activeChildSessionIDsByParent[endpoint.sessionID]?.isEmpty == false
        }

        func agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
            persistedActiveChildSessionIDsByParent[endpoint.sessionID]?.isEmpty == false
        }

        var snapshotOverrides: [UUID: DomainAgentSessionObservationSnapshot] = [:]
        var supplementalNeedsUser: [UUID: Bool] = [:]
        func agentSessionLinkSupplementalNeedsUser(for candidate: AgentSessionLinkEndpointCandidate) -> Bool? {
            supplementalNeedsUser[candidate.sessionID]
        }

        var installCountsBySession: [UUID: Int] = [:]
        var liveObservations: [UUID: () -> Void] = [:]
        var waitingOnByEndpoint: [DomainAgentSessionLinkEndpointIdentity: DomainAgentSessionWaitingOn] = [:]
        /// Per-observer saved Auto-wake selections, so a test can prove which session's set a write
        /// actually read and replaced.
        var autoWakeTargetsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Set<UUID>] = [:]
        var publishedProps: [UUID: AgentMonitorPillProps] = [:]
        var publishedPromptInventories: [UUID: AgentSessionLinkPromptInventory] = [:]
        var localInputIndexes: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkRetainedLocalInputIndex] = [:]
        var localInputSnapshotReads = 0
        var localInputRecordVisits = 0
        // Real-target transport regressions forward the production view-model lookup rather than
        // constructing an independent index that never encounters transcript retention.
        var localInputSnapshotOverride: ((DomainAgentSessionLinkEndpointIdentity, Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot?)?
        func agentSessionLinkLocalInputSnapshot(for endpoint: DomainAgentSessionLinkEndpointIdentity, includeRecords: Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
            localInputSnapshotReads += 1
            if let localInputSnapshotOverride { return localInputSnapshotOverride(endpoint, includeRecords) }
            guard candidatesByEndpoint[endpoint] != nil, let snapshot = localInputIndexes[endpoint]?.snapshot else { return nil }
            if includeRecords { localInputRecordVisits += snapshot.records.count
                return snapshot
            }
            return .init(
                epoch: snapshot.epoch,
                revision: snapshot.revision,
                producedThrough: snapshot.producedThrough,
                droppedThrough: snapshot.droppedThrough,
                records: []
            )
        }

        var transcriptPages: [UUID: AgentSessionLinkTranscriptPage] = [:]
        /// Recorded reader identity for the most recent read, so a test can prove the observer's own
        /// session ID reaches the sanitizer rather than being dropped at the host boundary.
        var lastTranscriptReaderSessionID: UUID?
        var transcriptMaterializations = 0
        /// Runs *inside* the transcript materialization, standing in for the real host's off-actor
        /// canonical projection. It is the suspension point a user's Stop can land in, so a test can
        /// revoke exactly where the read's post-await release gate has to arbitrate.
        var duringTranscriptPage: (() async -> Void)?
        /// Outcome the fake send transaction returns, plus the requests it observed.
        var sendOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.targetNotIdle)
        var sendRequests: [(candidate: AgentSessionLinkEndpointCandidate, request: AgentSessionLinkSendRequest)] = []
        var sendCommitOutcomes: [AgentSessionLinkSendCommitOutcome] = []
        /// Every liveness answer the transaction was handed, in order.
        var sendLivenessReadings: [AgentSessionLinkSendLiveness] = []
        /// Overrides the target window's teardown state without removing its candidate.
        var targetWindowIsClosing = false
        /// When true the fake invokes the commit fence exactly as the real host does.
        var invokesSendCommit = true
        var readsLivenessAfterCommit = false
        /// Runs after the reservation exists but before the commit fence, so a test can land a
        /// revocation exactly in the window the fence is designed to arbitrate.
        var beforeSendCommit: (() async -> Void)?
        /// Runs after authorization commits but before the delivery settles.
        var afterSendCommit: (() async -> Void)?
        /// Per-session call counts, so a test can prove which projection path the UI actually uses.
        var observationSnapshotCalls: [UUID: Int] = [:]
        var statusProjectionCalls: [UUID: Int] = [:]
        var failObservationInstall = false
        /// Invoked on every candidate read so a test can simulate drift between reads.
        var onCandidatesRead: ((Int) -> Void)?
        private(set) var candidateReadCount = 0
        var lastExactIncludesLocation: Bool?
        var lastUUIDIncludesLocation: Bool?
        var exactCandidateReadCount = 0
        var uuidCandidateReadCount = 0
        var onUUIDCandidatesRead: ((Set<UUID>) -> Void)?

        func agentSessionLinkCandidate(
            for endpoint: DomainAgentSessionLinkEndpointIdentity, includeLocation: Bool
        ) -> AgentSessionLinkEndpointCandidate? {
            lastExactIncludesLocation = includeLocation
            exactCandidateReadCount += 1
            let candidate = candidatesByEndpoint[endpoint].flatMap(currentCandidate)
            boundedCandidateVisits += candidate == nil ? 0 : 1
            return candidate?.domainEndpoint == endpoint ? candidate : nil
        }

        func agentSessionLinkCandidates(
            forSessionIDs sessionIDs: Set<UUID>, includeLocation: Bool
        ) -> [UUID: [AgentSessionLinkEndpointCandidate]] {
            lastUUIDIncludesLocation = includeLocation
            uuidCandidateReadCount += 1
            onUUIDCandidatesRead?(sessionIDs)
            return Dictionary(uniqueKeysWithValues: sessionIDs.map { id in
                let matches = (candidatesBySession[id] ?? []).compactMap(currentCandidate).filter { $0.sessionID == id }
                boundedCandidateVisits += matches.count
                return (id, matches)
            })
        }

        func agentSessionLinkCandidates(includeLocation _: Bool) -> [AgentSessionLinkEndpointCandidate] {
            candidateReadCount += 1
            onCandidatesRead?(candidateReadCount)
            return candidates.compactMap(currentCandidate)
        }

        func agentSessionLinkObservationSnapshot(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> DomainAgentSessionObservationSnapshot {
            observationSnapshotCalls[candidate.sessionID, default: 0] += 1
            return snapshotOverrides[candidate.sessionID] ?? DomainAgentSessionObservationSnapshot(
                sessionID: candidate.sessionID,
                displayName: candidate.displayName,
                providerDisplayName: candidate.providerDisplayName,
                status: .idle,
                board: .empty,
                idleForSend: true,
                pendingInteractionKind: nil,
                latestVisibleAssistantPreview: "seeded",
                visibleRowCount: 2,
                lastActivityAt: Date(timeIntervalSince1970: 100)
            )
        }

        func agentSessionLinkSetWaitingOn(
            _ waitingOn: DomainAgentSessionWaitingOn?,
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            guard candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return false }
            waitingOnByEndpoint[endpoint] = waitingOn
            return true
        }

        func agentSessionLinkAutoWakeSelection(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> AgentSessionLinkAutoWakeSelection {
            AgentSessionLinkAutoWakeSelection(
                enabled: false,
                targetSessionIDs: autoWakeTargetsByEndpoint[candidate.domainEndpoint] ?? []
            )
        }

        func agentSessionLinkSetWakePolicy(
            _ change: AgentSessionLinkExecutionRuntime.WakePolicyChange,
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> Bool {
            guard case let .selectedTargets(targetSessionIDs) = change,
                  candidates.contains(where: { $0.domainEndpoint == endpoint }) else { return false }
            autoWakeTargetsByEndpoint[endpoint] = targetSessionIDs
            return true
        }

        func agentSessionLinkStatusProjection(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> AgentSessionLinkStatusProjection? {
            statusProjectionCalls[candidate.sessionID, default: 0] += 1
            let snapshot = snapshotOverrides[candidate.sessionID]
            return AgentSessionLinkStatusProjection(
                status: snapshot?.status ?? .idle,
                pendingInteractionKind: snapshot?.pendingInteractionKind,
                lastActivityAt: snapshot?.lastActivityAt ?? Date(timeIntervalSince1970: 100)
            )
        }

        /// Runs inside the observation install, which `addMonitorLink` performs after `activateLink`
        /// has made the grant live and before the projection refresh republishes — a point strictly
        /// inside the window a concurrently dispatching provider turn composes its supplement in.
        var duringObservationInstall: ((FakeEndpointHost) -> Void)?

        var duringSubagentCensus: (() async -> Void)?

        func agentSessionLinkRefreshSubagentCensus(for _: [AgentSessionLinkEndpointCandidate]) async {
            await duringSubagentCensus?()
        }

        func agentSessionLinkInstallObservation(
            for candidate: AgentSessionLinkEndpointCandidate,
            onChange: @escaping @MainActor () -> Void
        ) -> AgentSessionLinkObservationToken? {
            duringObservationInstall?(self)
            guard !failObservationInstall else { return nil }
            let sessionID = candidate.sessionID
            installCountsBySession[sessionID, default: 0] += 1
            liveObservations[sessionID] = onChange
            return AgentSessionLinkObservationToken { [weak self] in
                self?.liveObservations.removeValue(forKey: sessionID)
            }
        }

        /// Keyed by exact endpoint, so a test can prove a publication reached the granted
        /// incarnation rather than merely some session carrying the same UUID.
        var publishedPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] = [:]
        var publishedInventoriesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]

        func agentSessionLinkPublishProjection(
            _ props: AgentMonitorPillProps,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            publishedPropsByEndpoint[endpoint] = props
            publishedProps[endpoint.sessionID] = props
        }

        func agentSessionLinkPublishPromptInventory(
            _ inventory: AgentSessionLinkPromptInventory,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            guard promptInventoryHoldsByEndpoint[endpoint] == nil else { return }
            publishedInventoriesByEndpoint[endpoint] = inventory
            publishedPromptInventories[endpoint.sessionID] = inventory
            promptViewModel?.linkExecutionRuntime.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
        }

        /// Passive queues recorded per exact endpoint, with a publication counter: a test has to be
        /// able to prove not only *what* was published but that a presentation-only repaint published
        /// nothing at all.
        var publishedPassiveNoticesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPassiveStatusNotices.Snapshot] = [:]
        private(set) var passiveNoticePublicationCount = 0

        func agentSessionLinkPublishPassiveStatusNotices(
            _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
            to endpoint: DomainAgentSessionLinkEndpointIdentity
        ) {
            passiveNoticePublicationCount += 1
            publishedPassiveNoticesByEndpoint[endpoint] = snapshot
            promptViewModel?.linkExecutionRuntime.agentSessionLinkPublishPassiveStatusNotices(snapshot, to: endpoint)
        }

        /// Mirrors the real store's fence, because the bridge's contract is that a publication
        /// landing inside a withheld window is refused rather than merely overwritten later.
        var promptInventoryHoldsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: UInt64] = [:]
        var retractedInventoriesByEndpoint:
            [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]
        private var nextPromptInventoryHoldToken: UInt64 = 0

        func agentSessionLinkWithholdPromptInventory(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> UInt64? {
            nextPromptInventoryHoldToken += 1
            promptInventoryHoldsByEndpoint[endpoint] = nextPromptInventoryHoldToken
            if let inventory = publishedInventoriesByEndpoint[endpoint] {
                retractedInventoriesByEndpoint[endpoint] = inventory
                publishedInventoriesByEndpoint.removeValue(forKey: endpoint)
                publishedPromptInventories.removeValue(forKey: endpoint.sessionID)
            }
            return nextPromptInventoryHoldToken
        }

        func agentSessionLinkReleasePromptInventoryHold(
            _ token: UInt64?,
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            publishing inventory: AgentSessionLinkPromptInventory?
        ) {
            guard let token else { return }
            let ownsFence = promptInventoryHoldsByEndpoint[endpoint] == token
            if ownsFence {
                promptInventoryHoldsByEndpoint.removeValue(forKey: endpoint)
            }
            guard let value = inventory
                ?? (ownsFence ? retractedInventoriesByEndpoint[endpoint] : nil)
            else {
                return
            }
            publishedInventoriesByEndpoint[endpoint] = value
            publishedPromptInventories[endpoint.sessionID] = value
        }

        func agentSessionLinkTranscriptPage(
            for candidate: AgentSessionLinkEndpointCandidate,
            anchor: AgentSessionLinkTranscriptAnchor?,
            direction: AgentSessionLinkReadDirectionInput,
            maxItems: Int,
            maxOutputBytes: Int,
            readerSessionID: UUID?
        ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
            transcriptMaterializations += 1
            lastTranscriptReaderSessionID = readerSessionID
            await duringTranscriptPage?()
            return transcriptPages[candidate.sessionID].map { .success($0) } ?? .failure(.targetLoading)
        }

        func agentSessionLinkSendLiveness(
            observer: DomainAgentSessionLinkEndpointIdentity,
            target: DomainAgentSessionLinkEndpointIdentity
        ) -> AgentSessionLinkSendLiveness {
            let live = candidates.map(\.domainEndpoint)
            return AgentSessionLinkSendLiveness(
                observerEndpointIsLive: live.contains(observer),
                targetEndpointIsLive: live.contains(target),
                targetWindowIsClosing: targetWindowIsClosing
            )
        }

        func agentSessionLinkPerformSend(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkSendRequest,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkSendTransactionOutcome {
            sendRequests.append((candidate, request))
            sendLivenessReadings.append(liveness())
            await beforeSendCommit?()
            if invokesSendCommit {
                let commit = await commitAuthorization()
                sendCommitOutcomes.append(commit)
                await afterSendCommit?()
                guard commit == .committed else {
                    return .blocked(commit == .shuttingDown ? .shuttingDown : .linkRevoked)
                }
                if readsLivenessAfterCommit {
                    let postCommitLiveness = liveness()
                    sendLivenessReadings.append(postCommitLiveness)
                    if !postCommitLiveness.permitsDelivery {
                        return .blocked(.invalidated(postCommitLiveness, postCommit: true))
                    }
                }
            }
            return sendOutcome
        }

        var compactRequests: [(AgentSessionLinkEndpointCandidate, AgentSessionLinkCompactRequest)] = []
        var compactOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.targetNotIdle)

        func agentSessionLinkPerformCompact(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkCompactRequest,
            liveness _: @escaping AgentSessionLinkSendLivenessProbe,
            commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkSendTransactionOutcome {
            compactRequests.append((candidate, request))
            if invokesSendCommit {
                let commit = await commitAuthorization()
                sendCommitOutcomes.append(commit)
                guard commit == .committed else {
                    return .blocked(commit == .shuttingDown ? .shuttingDown : .linkRevoked)
                }
            }
            return compactOutcome
        }

        var stopRequests: [(AgentSessionLinkEndpointCandidate, AgentSessionLinkStopRequest)] = []
        var routeStopToInteractionRuntime = false
        var stopResult: DomainAgentSessionLinkStopReceipt.Result = .notRunning
        var stopTeardownCompleted: Bool?
        var currentStopRunID: UUID?
        var stoppedRunIDs: [UUID] = []
        var stopLivenessReadings: [AgentSessionLinkSendLiveness] = []

        func agentSessionLinkPerformStop(
            to candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkStopRequest,
            liveness: @escaping AgentSessionLinkSendLivenessProbe,
            commitAuthorization: @MainActor () async -> AgentSessionLinkSendCommitOutcome
        ) async -> AgentSessionLinkStopTransactionOutcome {
            stopRequests.append((candidate, request))
            let admissionLiveness = liveness()
            stopLivenessReadings.append(admissionLiveness)
            guard admissionLiveness.permitsDelivery else { return .blocked(.endpointInvalidated) }
            if routeStopToInteractionRuntime, let interactionRuntime {
                return await interactionRuntime.agentSessionLinkPerformStop(
                    to: candidate, request: request, liveness: liveness,
                    commitAuthorization: commitAuthorization
                )
            }
            await beforeSendCommit?()
            let commit = await commitAuthorization()
            sendCommitOutcomes.append(commit)
            await afterSendCommit?()
            guard commit == .committed else { return .blocked(commit.refusal) }
            let postCommitLiveness = liveness()
            stopLivenessReadings.append(postCommitLiveness)
            guard postCommitLiveness.permitsDelivery else { return .blocked(.endpointInvalidated) }
            if let currentStopRunID {
                stoppedRunIDs.append(currentStopRunID)
            }
            return .settled(DomainAgentSessionLinkStopReceipt(
                requestID: request.requestID,
                targetSessionID: candidate.sessionID,
                result: stopResult,
                stopRequested: stopResult == .stopped,
                teardownCompleted: stopTeardownCompleted,
                auditStatus: .notRequired,
                settledAt: Date(timeIntervalSince1970: 2000)
            ))
        }

        /// Every snooze call the bridge actually admitted, so a test can prove a denial never reached
        /// the owning session at all rather than being refused once it got there.
        var snoozeProjectionCalls: [(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            reference: DomainAgentSessionLinkReference
        )] = []
        var snoozeMutationCalls: [(
            endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            reference: DomainAgentSessionLinkReference,
            command: AgentSessionLinkAutoWakeSnoozeCommand,
            origin: AgentSessionLinkAutoWakeSnoozeOrigin
        )] = []
        var snoozeProjectionResult:
            Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> =
            .success(nil)
        var snoozeMutationResult:
            Result<
                AgentSessionLinkAutoWakeSnoozeMutationOutcome,
                AgentSessionLinkAutoWakeSnoozeFailure
            > = .success(AgentSessionLinkAutoWakeSnoozeMutationOutcome(
                change: .snoozed,
                projection: nil,
                currentDispatchAlreadyStarted: false
            ))

        func agentSessionLinkAutoWakeSnoozeProjection(
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            expectedReference: DomainAgentSessionLinkReference
        ) -> Result<AgentSessionLinkAutoWakeSnoozeProjection?, AgentSessionLinkAutoWakeSnoozeFailure> {
            snoozeProjectionCalls.append((endpoint, targetSessionID, expectedReference))
            return snoozeProjectionResult
        }

        func agentSessionLinkMutateAutoWakeSnooze(
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            targetSessionID: UUID,
            expectedReference: DomainAgentSessionLinkReference,
            command: AgentSessionLinkAutoWakeSnoozeCommand,
            origin: AgentSessionLinkAutoWakeSnoozeOrigin
        ) -> Result<
            AgentSessionLinkAutoWakeSnoozeMutationOutcome,
            AgentSessionLinkAutoWakeSnoozeFailure
        > {
            snoozeMutationCalls.append((endpoint, targetSessionID, expectedReference, command, origin))
            return snoozeMutationResult
        }

        func fireObservation(for sessionID: UUID) {
            liveObservations[sessionID]?()
        }

        // MARK: Management

        /// Real target view model the interaction calls route to, standing in for the window host.
        var interactionRuntime: AgentSessionLinkExecutionRuntime?
        /// Runs just before the bridge's final authority fence, so a test can revoke exactly there.
        var beforeInteractionAuthorize: (@MainActor @Sendable () async -> Void)?

        func agentSessionLinkPendingInteraction(
            for candidate: AgentSessionLinkEndpointCandidate
        ) -> AgentSessionLinkPendingInteractionInspection {
            interactionRuntime?.agentSessionLinkPendingInteraction(for: candidate) ?? .none
        }

        func agentSessionLinkRespondToPendingInteraction(
            for candidate: AgentSessionLinkEndpointCandidate,
            request: AgentSessionLinkInteractionResponseRequest,
            authorize: @escaping @MainActor @Sendable () async -> Bool
        ) async -> AgentSessionLinkInteractionResponseOutcome {
            guard let interactionRuntime else { return .unavailable }
            let beforeAuthorize = beforeInteractionAuthorize
            return await interactionRuntime.agentSessionLinkRespondToPendingInteraction(
                for: candidate,
                request: request,
                authorize: {
                    await beforeAuthorize?()
                    return await authorize()
                }
            )
        }
    }

    // MARK: - Tool advertisement recorder

    final class ApprovalRecordingCodexController: CodexSessionControllerPassiveStubDefaults {
        let recorder = LifecycleRecorder()

        var events: AsyncStream<CodexNativeSessionController.Event> {
            AsyncStream { $0.finish() }
        }

        func shutdown() async {}

        func respondToServerRequest(receipt: CodexServerRequestReceipt, result: [String: Any]) async -> CodexServerResponseDelivery {
            recorder.record("\(receipt.requestID.displayValue):\(result["decision"] as? String ?? "unknown")")
            return .written
        }
    }

    /// Records every session the bridge asks to re-advertise `agent_session_link` for.
    ///
    /// An actor because the bridge's invalidator is `@Sendable` and is awaited off the test's
    /// MainActor context. Order is preserved so a test can assert *which* endpoint was invalidated
    /// and in what sequence, not merely how many invalidations happened.
    actor ToolAdvertisementRecorder {
        private(set) var invalidatedSessionIDs: [UUID] = []

        func record(_ sessionID: UUID) {
            invalidatedSessionIDs.append(sessionID)
        }

        func count() -> Int {
            invalidatedSessionIDs.count
        }

        func count(of sessionID: UUID) -> Int {
            invalidatedSessionIDs.count(where: { $0 == sessionID })
        }

        func drain() -> [UUID] {
            defer { invalidatedSessionIDs = [] }
            return invalidatedSessionIDs
        }
    }

    // MARK: - Fixtures

    func makeAuthority() -> DomainAgentSessionLinkAuthority {
        DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(),
                lifecycleGeneration: 1,
                processID: 1,
                mode: .app,
                createdAt: Date(timeIntervalSince1970: 0)
            ),
            now: { Date(timeIntervalSince1970: 1000) }
        )
    }

    func makeCandidate(
        windowID: Int,
        sessionID: UUID = UUID(),
        workspaceID: UUID = UUID(),
        tabID: UUID = UUID(),
        persistentBindingGeneration: UUID? = UUID(),
        bindingTransitionGeneration: UInt64 = 1,
        hasLoadedPersistedState: Bool = true,
        bindingTransitionInProgress: Bool = false,
        isTopLevel: Bool = true,
        isClosing: Bool = false,
        isMCPControlled: Bool = false,
        isMCPOriginated: Bool = false,
        roleAllowsOutboundMonitoring: Bool = true,
        displayName: String = "Session",
        providerDisplayName: String? = "Codex CLI",
        locationLabel: String? = "worktree/main",
        isDeletionInProgress: Bool = false
    ) -> AgentSessionLinkEndpointCandidate {
        // This fake models an already restored endpoint unless the caller asks for loading or
        // unbound state. The proof must identify the same incarnation as the candidate.
        let readiness: AgentSessionRestorationReadiness
        if let persistentBindingGeneration {
            let token = AgentSessionRestorationBindingToken(
                bindingIdentity: AgentPersistentSessionBindingIdentity(
                    tabID: tabID, sessionID: sessionID, generation: persistentBindingGeneration
                ),
                bindingTransitionGeneration: bindingTransitionGeneration
            )
            readiness = hasLoadedPersistedState
                ? .authoritative(token, .persistedPayloadApplied)
                : .pending(token)
        } else {
            readiness = .unbound
        }
        return AgentSessionLinkEndpointCandidate(
            windowID: windowID,
            workspaceID: workspaceID,
            tabID: tabID,
            sessionID: sessionID,
            persistentBindingGeneration: persistentBindingGeneration,
            bindingTransitionGeneration: bindingTransitionGeneration,
            isTopLevel: isTopLevel,
            hasLoadedPersistedState: hasLoadedPersistedState,
            bindingTransitionInProgress: bindingTransitionInProgress,
            isClosing: isClosing,
            isMCPControlled: isMCPControlled,
            isMCPOriginated: isMCPOriginated,
            roleAllowsOutboundMonitoring: roleAllowsOutboundMonitoring,
            displayName: displayName,
            providerDisplayName: providerDisplayName,
            locationLabel: locationLabel,
            restorationReadiness: readiness,
            isDeletionInProgress: isDeletionInProgress
        )
    }

    /// These interaction fixtures supply the restored in-memory payload themselves. Install that
    /// payload's durable identity and current-generation proof before exercising link authority;
    /// allocating a fresh creation alone deliberately leaves ordinary operations unavailable.
    func installRestoredFixtureBinding(
        _ session: AgentModeViewModel.TabSession,
        in viewModel: AgentModeViewModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> UUID {
        let sessionID = UUID()
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: sessionID, on: session, updateWorkspaceMetadata: true
        ), file: file, line: line)
        session.hasLoadedPersistedState = true
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative, file: file, line: line)
        return sessionID
    }

    struct Fixture {
        let authority: DomainAgentSessionLinkAuthority
        let host: FakeEndpointHost
        let bridge: AgentSessionLinkRuntimeBridge
        let observer: AgentSessionLinkEndpointCandidate
        let target: AgentSessionLinkEndpointCandidate
        let advertisement: ToolAdvertisementRecorder
    }

    /// LOCAL DIAGNOSTIC ONLY: warm Step2 bridge-with-indexed-fake-host refreshes.
    func makeFixture(observerWindowID: Int = 1, targetWindowID: Int = 2) -> Fixture {
        let authority = makeAuthority()
        let host = FakeEndpointHost()
        // Re-entrancy probes install closures that capture the fixture back through its host.
        // Clearing them at teardown breaks the host → hook → fixture retain cycle for every test,
        // including ones that leave the hooks installed on a failure or early return path.
        addTeardownBlock { [host] in
            host.onPublishCreatorNames = nil
            host.onCandidatesRead = nil
        }
        let observer = makeCandidate(windowID: observerWindowID, displayName: "Planning")
        let target = makeCandidate(windowID: targetWindowID, displayName: "Build API")
        host.candidates = [observer, target]
        let advertisement = ToolAdvertisementRecorder()
        let bridge = AgentSessionLinkRuntimeBridge(
            authority: authority,
            host: host,
            toolAdvertisementInvalidator: { sessionID in
                await advertisement.record(sessionID)
            },
            now: { Date(timeIntervalSince1970: 1000) }
        )
        return Fixture(
            authority: authority,
            host: host,
            bridge: bridge,
            observer: observer,
            target: target,
            advertisement: advertisement
        )
    }

    func oversightRoute(model: AppOversightConfirmation) -> AppDeepLinkRouter {
        AppDeepLinkRouter(windowStatesManager: .shared) { operations in
            await model.present(operations, showPanel: false)
        }
    }

    func oversightModel(_ fixture: Fixture) -> AppOversightConfirmation {
        AppOversightConfirmation(resolve: { ids, _ in
            Dictionary(grouping: fixture.host.candidates.filter { ids.contains($0.sessionID) }, by: \.sessionID)
        }, authority: fixture.authority, bridge: fixture.bridge)
    }

    func oversightURL(_ fixture: Fixture, action: String, append: String = "") throws -> URL {
        try XCTUnwrap(URL(string: "repoprompt-ce://agent/oversight?op=\(action):\(fixture.observer.sessionID):\(fixture.target.sessionID)\(append)"))
    }

    func addLink(_ fixture: Fixture) async -> AgentMonitorAddOutcome {
        await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
    }

    struct PresentationDrainBudgetExceeded: Error {}

    /// Drains the presentation pipelines with a polling-iteration budget: a non-converging
    /// producer fails the test and stops further settled-state assertions instead of hanging.
    func settleMonitorRefreshWithinBudget(
        _ bridge: AgentSessionLinkRuntimeBridge,
        maxYields: Int = 200_000,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        guard await bridge.test_settleMonitorProjectionRefresh(maxYields: maxYields) else {
            XCTFail(
                "Candidate presentation pipelines did not settle within \(maxYields) polling iterations",
                file: file,
                line: line
            )
            throw PresentationDrainBudgetExceeded()
        }
    }

    /// Reads the live link reference from the authority rather than assuming generation numbering.
    func linkReference(
        _ fixture: Fixture,
        observer: UUID? = nil,
        target: UUID? = nil
    ) async -> DomainAgentSessionLinkReference? {
        let inventory = await fixture.authority.links(forObserver: observer ?? fixture.observer.sessionID)
        guard let item = inventory.items.first(where: {
            $0.targetSessionID == (target ?? fixture.target.sessionID)
        }) else { return nil }
        return DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)
    }

    // MARK: - Management delegation

    func authorizedTarget(
        _ bridge: AgentSessionLinkRuntimeBridge,
        operation: DomainAgentSessionTargetOperation,
        observer: AgentSessionLinkEndpointCandidate,
        target: AgentSessionLinkEndpointCandidate
    ) async throws -> AgentSessionLinkRuntimeBridge.AuthorizedTarget {
        switch await bridge.authorizeTarget(
            operation: operation,
            observerEndpoint: observer.domainEndpoint,
            targetSessionID: target.sessionID
        ) {
        case let .success(authorized):
            return authorized
        case let .failure(failure):
            throw MCPError.internalError("expected an authorized target, got \(failure)")
        }
    }

    func interactionRequest(
        _ interactionID: UUID,
        _ args: [String: Value]
    ) throws -> AgentSessionLinkInteractionResponseRequest {
        try AgentSessionLinkInteractionResponseRequest(
            interactionID: interactionID,
            payload: AgentRunMCPToolService.parseResponsePayload(args: args)
        )
    }

    func authorizationFailure(
        _ result: Result<AgentSessionLinkRuntimeBridge.AuthorizedTarget, AgentSessionLinkRuntimeBridge.AuthorizationFailure>
    ) -> AgentSessionLinkRuntimeBridge.AuthorizationFailure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    func makePresentationTestQuestion(_ prompt: String = "Continue?") throws -> AgentAskUserInteraction {
        try MCPAskUserToolProvider.parseAskUserInteraction(
            args: ["question": .string(prompt)], defaultTimeout: 30
        ).interaction
    }

    func pollState(
        _ fixture: Fixture,
        observer: AgentSessionLinkEndpointCandidate? = nil,
        target: UUID? = nil
    ) async -> DomainAgentSessionLinkTargetState? {
        let lease = await fixture.authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: (observer ?? fixture.observer).domainEndpoint,
            targetSessionID: target ?? fixture.target.sessionID
        )
        guard case let .success(lease) = lease else { return nil }
        return await fixture.authority.targetState(for: lease)
    }

    /// The observer's first outbound row as the dashboard would render it.
    func outboundRow(
        _ fixture: Fixture,
        observer: UUID? = nil
    ) -> AgentMonitorPillProps.Outbound? {
        fixture.host.publishedProps[observer ?? fixture.observer.sessionID]?.outbound.first
    }

    /// Delivers one target observation and drains both refresh paths, so assertions read settled
    /// rows rather than whichever repaint happened to be requested.
    func publishTargetActivity(
        _ fixture: Fixture,
        status: DomainAgentSessionLinkStatus,
        activity: TimeInterval
    ) async {
        await publishActivity(fixture, for: fixture.target, status: status, activity: activity)
    }

    /// The same delivery for any overseen target, so a multi-target queue can be driven one target at
    /// a time.
    func publishActivity(
        _ fixture: Fixture,
        for target: AgentSessionLinkEndpointCandidate,
        status: DomainAgentSessionLinkStatus,
        activity: TimeInterval
    ) async {
        fixture.host.snapshotOverrides[target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: target.sessionID,
            displayName: target.displayName,
            providerDisplayName: "Codex CLI",
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: activity)
        )
        fixture.host.fireObservation(for: target.sessionID)
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
    }

    // MARK: - Passive status notices

    func passiveSnapshot(
        _ fixture: Fixture,
        observer: AgentSessionLinkEndpointCandidate? = nil
    ) -> AgentSessionLinkPassiveStatusNotices.Snapshot? {
        fixture.host.publishedPassiveNoticesByEndpoint[(observer ?? fixture.observer).domainEndpoint]
    }

    func passiveTransitions(
        _ snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot?
    ) -> [String] {
        snapshot?.entries.map { "\($0.fromStatus.rawValue)->\($0.toStatus.rawValue)" } ?? []
    }

    /// Collection is an always-on property of a live, eligible direct link, so there is nothing to
    /// switch on: settling the authoritative pass is the whole setup.
    func settlePassive(_ fixture: Fixture) async {
        await fixture.bridge.test_settleMonitorProjectionRefresh()
    }

    func snoozeFailure(
        _ result: Result<some Any, AgentSessionLinkAutoWakeSnoozeFailure>
    ) -> AgentSessionLinkAutoWakeSnoozeFailure? {
        guard case let .failure(failure) = result else { return nil }
        return failure
    }

    // MARK: - Operation-time observer capability

    /// Same endpoint incarnation, different capability: the identity check alone cannot see this.
    func replaceObserver(
        _ fixture: Fixture,
        isMCPControlled: Bool = false,
        isMCPOriginated: Bool = false,
        roleAllowsOutboundMonitoring: Bool = true,
        bindingTransitionInProgress: Bool = false
    ) {
        let mutated = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration ?? UUID(),
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            bindingTransitionInProgress: bindingTransitionInProgress,
            isMCPControlled: isMCPControlled,
            isMCPOriginated: isMCPOriginated,
            roleAllowsOutboundMonitoring: roleAllowsOutboundMonitoring,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        XCTAssertEqual(
            mutated.domainEndpoint,
            fixture.observer.domainEndpoint,
            "The capability change must not move the endpoint incarnation, or the test proves nothing"
        )
        fixture.host.candidates = fixture.host.candidates.map {
            $0.sessionID == fixture.observer.sessionID ? mutated : $0
        }
    }

    // MARK: - Atomic idle-only send

    func authorizedSendTarget(
        _ fixture: Fixture
    ) async -> AgentSessionLinkRuntimeBridge.AuthorizedTarget? {
        await fixture.bridge.authorizeTarget(
            operation: .monitorSend,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ).success
    }

    func delivered(
        state: DomainAgentSessionLinkDeliveryState = .runStarted,
        runState: String = "running"
    ) -> AgentSessionLinkSendTransactionOutcome {
        .delivered(AgentSessionLinkSendDelivery(
            targetItemID: UUID(),
            acceptedAt: Date(timeIntervalSince1970: 2000),
            deliveryState: state,
            resultingRunState: runState
        ))
    }

    // MARK: - Compaction

    func authorizedCompactTarget(
        _ fixture: Fixture
    ) async -> AgentSessionLinkRuntimeBridge.AuthorizedTarget? {
        await fixture.bridge.authorizeTarget(
            operation: .monitorCompact,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        ).success
    }

    func stageReadyTarget(_ fixture: Fixture) {
        fixture.host.invokesSendCommit = true
        fixture.host.sendOutcome = delivered()
    }

    // MARK: - Two-window add/revoke/status integration

    /// Publishes one target status and settles the projection pass it triggers.
    func publishStatus(
        _ fixture: Fixture,
        _ status: DomainAgentSessionLinkStatus,
        pendingInteraction: DomainAgentSessionLinkPendingInteractionKind? = nil,
        pendingApprovalID: UUID? = nil,
        preview: String? = nil,
        at seconds: TimeInterval
    ) async {
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: status,
            board: .empty,
            idleForSend: status == .idle && pendingInteraction == nil,
            pendingInteractionKind: pendingInteraction,
            pendingApprovalID: pendingApprovalID,
            latestVisibleAssistantPreview: preview,
            visibleRowCount: Int(seconds),
            lastActivityAt: Date(timeIntervalSince1970: seconds)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()
    }

    // MARK: - Cross-window tool advertisement isolation

    /// Advertisement notifications one membership change produces.
    ///
    /// Two, on purpose: the add/revoke path notifies inline, and the change feed notifies again when
    /// it delivers the matching authority event. The inline call is what keeps the notification alive
    /// when the feed's bounded buffer drops an event; the feed call is what still covers transitions
    /// the bridge did not initiate itself, such as the stale-endpoint sweep. Both are idempotent
    /// `tools/list` notifications, so the cost of the overlap is one redundant refresh and the cost of
    /// dropping either is an observer stuck advertising the wrong catalog.
    static let invalidationsPerMembershipChange = 2

    /// Waits for at least `count` advertisement invalidations, then returns everything recorded.
    func awaitInvalidations(
        _ fixture: Fixture,
        count: Int,
        _ description: String
    ) async throws -> [UUID] {
        try await AsyncTestWait.waitUntil(description) {
            await fixture.advertisement.count() >= count
        }
        return await fixture.advertisement.drain()
    }

    /// Drains every invalidation recorded so far, fencing against **both** notification sources.
    ///
    /// The inline and feed notifications are not ordered against each other, so counting alone cannot
    /// prove nothing earlier is still in flight — the count can be reached by two notifications for a
    /// late change while an earlier feed event is still queued. Adding a link for an unrelated
    /// observer and waiting for *its* feed notification restores the proof: the feed is a serial
    /// `for await` loop, so its notification for the fence event cannot arrive before its notification
    /// for anything enqueued ahead of it.
    ///
    /// Returns everything recorded up to the fence, with the fence's own notifications removed.
    func drainInvalidationsBehindFence(_ fixture: Fixture) async throws -> [UUID] {
        let fence = makeCandidate(windowID: 97, displayName: "Fence")
        fixture.host.candidates.append(fence)
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fence.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        ) else {
            XCTFail("fence link add failed")
            return []
        }
        try await AsyncTestWait.waitUntil("both fence invalidations") {
            await fixture.advertisement.count(of: fence.sessionID)
                >= Self.invalidationsPerMembershipChange
        }
        return await fixture.advertisement.drain().filter { $0 != fence.sessionID }
    }

    @discardableResult
    func installLaneIntentStore(
        _ fixture: Fixture,
        mode: AgentSessionOversightPersistenceMode = .enabled,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = AgentSessionOversightIntentStore(
            fileURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: directory.appendingPathComponent(
                AgentSessionOversightIntentStore.backupsDirectoryName, isDirectory: true
            ),
            mode: mode,
            beforeCommit: beforeCommit
        )
        laneIntentStores[directory] = store
        fixture.bridge.installIntentStore(store)
        return directory
    }

    /// Durable read-back must follow a retryable save failure (for example bounded-admission
    /// `writerBusy` under CI load) into the store's own scheduled retry. The production
    /// `serializationBarrier` deliberately awaits only the current attempt so termination never
    /// waits on a retry loop. This adds no attempt: it awaits the store's own tasks until nothing
    /// queued remains scheduled, and a store whose failures persist keeps it waiting.
    func awaitOutboxSettled(_ store: AgentSessionOversightIntentStore) async {
        while let task = await store.test_outboxProgressTask {
            await task.value
        }
    }

    func savedLaneIntents(
        in directory: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> [AgentSessionOversightIntent] {
        guard let original = laneIntentStores[directory] else {
            XCTFail("No installed lane continuity store", file: file, line: line)
            return []
        }
        await awaitOutboxSettled(original)
        let saveState = await original.saveState
        let saveDiagnostic = await original.diagnostic
        XCTAssertEqual(saveState, "saved", "Lane continuity was not saved: \(saveDiagnostic ?? "no diagnostic")", file: file, line: line)
        let liveIntents = await original.allIntents()
        let restored = AgentSessionOversightIntentStore(
            fileURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.filename),
            backupsDirectoryURL: directory.appendingPathComponent(AgentSessionOversightIntentStore.backupsDirectoryName),
            mode: .enabled
        )
        let load = await restored.loadForLaunch()
        guard case .ready = load else {
            let loadDiagnostic = await restored.diagnostic
            XCTFail("Saved lane continuity did not load (\(load)): \(loadDiagnostic ?? "no diagnostic")", file: file, line: line)
            return []
        }
        let restoredIntents = await restored.allIntents()
        XCTAssertEqual(restoredIntents, liveIntents, "Saved lane continuity differs from the original store's live intents", file: file, line: line)
        return restoredIntents
    }

    func laneRequest(_ fixture: Fixture, key: String = "create-1", message: String? = nil)
        -> AgentSessionLaneCreateRequest
    {
        AgentSessionLaneCreateRequest(
            idempotencyKey: key, role: "pair", sessionName: "New lane",
            message: message, workflowReference: nil
        )
    }

    func createLane(
        _ fixture: Fixture,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        request: AgentSessionLaneCreateRequest,
        workspaceName: String = "Original destination"
    ) async -> AgentSessionLaneCreateReceipt {
        await fixture.bridge.createLane(observerEndpoint: observerEndpoint, request: request) {
            .available(AgentSessionLaneDestination(windowID: fixture.observer.windowID, workspaceID: fixture.observer.workspaceID, workspaceName: workspaceName))
        }
    }

    func prepareCreatedLane(_ fixture: Fixture, saved: Bool = true) -> AgentSessionLinkEndpointCandidate {
        var lane = makeCandidate(windowID: 3, displayName: "New lane")
        let token = AgentSessionRestorationBindingToken(
            bindingIdentity: AgentPersistentSessionBindingIdentity(
                tabID: lane.tabID, sessionID: lane.sessionID,
                generation: lane.persistentBindingGeneration!
            ),
            bindingTransitionGeneration: lane.bindingTransitionGeneration
        )
        lane.restorationReadiness = .authoritative(token, .freshBindingDurablyCreated)
        fixture.host.laneCandidate = lane
        fixture.host.laneCreationOutcome = saved
            ? .created(sessionID: lane.sessionID, tabID: lane.tabID, bindingToken: token)
            : .creationIncomplete(sessionID: lane.sessionID, tabID: lane.tabID)
        return lane
    }

    func testComputerUseOrdinaryStopBlocksLinkAuthorityUntilRetirementCompletes() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture()
        let viewModel = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: false,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Stop must not install a controller") }
        )
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel, tabID: fixture.target.tabID, name: "Stop ownership barrier"
        )
        let session = viewModel.session(for: fixture.target.tabID)
        session.selectedAgent = .codexExec
        session.hasLoadedPersistedState = true
        session.runState = .running
        session.beginRunAttempt(source: "armed-stop-test")
        let controller = WedgeFakeCodexController(
            runID: AgentModeProcessRunIdentity.startFreshProcessRun(for: session), responses: []
        )
        let gate = TestReleaseFence(name: "ordinary Stop companion retirement before Link")
        controller.shutdownGate = gate
        session.codexController = controller
        session.codexControllerFeatureState = .init(computerUseEnabled: true, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false, capabilities: .disabled)
        session.codexConversationID = "armed-thread"
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        let coordinator = viewModel.test_codexCoordinator
        await coordinator.test_handleCodexNativeEvent(.turnStarted(turnID: "armed-turn"), session: session, sourceController: controller)
        addTeardownBlock { @MainActor in
            gate.release()
            await coordinator.shutdownCodexSession(session)
            withExtendedLifetime(workspace) {}
        }
        await viewModel.cancelAgentRun(tabID: session.tabID)
        let entered = await gate.waitUntilEntered(timeout: 4)
        XCTAssertTrue(entered)
        XCTAssertNil(session.codexController)
        XCTAssertNil(session.codexControllerFeatureState)
        XCTAssertNotNil(session.pendingCodexComputerUseActivation, "Per-chat arming survives ordinary Stop")
        var retirementBegan = false
        var retirementCompleted = false
        fixture.host.beforeActivation = { endpoint in
            guard endpoint == fixture.target.domainEndpoint else { return }
            retirementBegan = true
            await coordinator.awaitCodexComputerUseRetirement(for: session.tabID)
            retirementCompleted = true
        }
        let acquisition = Task { await addLink(fixture) }
        addTeardownBlock { @MainActor in
            gate.release()
            _ = await acquisition.value
        }
        try await AsyncTestWait.waitUntil("Link acquisition joins retirement", timeout: 4) { retirementBegan }
        XCTAssertFalse(retirementCompleted)
        let linkedWhileRetiring = await fixture.authority.hasActiveLink(endpoint: fixture.target.domainEndpoint)
        XCTAssertFalse(linkedWhileRetiring, "Authority must not publish before the armed controller stops")
        gate.release()
        guard case .added = await acquisition.value else { return XCTFail("Link acquisition must complete after retirement") }
        XCTAssertTrue(retirementCompleted)
        XCTAssertTrue(session.isCodexComputerUseArmed)
        let linkedAfterRetirement = await fixture.authority.hasActiveLink(endpoint: fixture.target.domainEndpoint)
        XCTAssertTrue(linkedAfterRetirement)
        XCTAssertEqual(controller.shutdownCount, 1)
        XCTAssertEqual(controller.interruptedTurnIDs, ["armed-turn"])
    }

    func testLinkedChatCanArmAndLinkUnlinkPreserveConsent() async throws {
        CodexComputerUseWorkflow.setEnabledForTesting(true)
        defer { CodexComputerUseWorkflow.setEnabledForTesting(nil) }
        let fixture = makeFixture()
        let vm = AgentModeViewModel(
            testWindowID: 1, testWorkspacePath: FileManager.default.temporaryDirectory.path,
            shouldManageCodexTooling: false,
            codexControllerFactory: { _, _, _, _, _, _ in fatalError("Arming must not launch") },
            testCodexComputerUseCompanionReady: { true }, testCodexComputerUseReservedEntryExists: { false }
        )
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(on: vm, tabID: fixture.target.tabID, name: "Consent test")
        let session = vm.session(for: fixture.target.tabID)
        session.selectedAgent = .codexExec
        session.runState = .idle
        _ = try installRestoredFixtureBinding(session, in: vm)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(vm, tabID: session.tabID)
        fixture.host.beforeActivation = { activating in
            if activating == fixture.target.domainEndpoint { await vm.linkExecutionRuntime.prepareForLinkActivation(endpoint) }
        }
        guard case .added = await addLink(fixture) else { return XCTFail("Link must activate") }
        let armed = await vm.armComputerUseForLocalUser(session: session)
        XCTAssertNil(armed)
        let activation = try XCTUnwrap(session.pendingCodexComputerUseActivation?.id)
        let admitted = await vm.test_codexCoordinator.test_computerUseForNextTurn(session: session)
        XCTAssertTrue(admitted)
        for _ in 0 ..< 2 {
            let currentReference = await linkReference(fixture)
            let reference = try XCTUnwrap(currentReference)
            await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
            XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation)
            guard case .added = await addLink(fixture) else { return XCTFail("Relink must activate") }
            XCTAssertEqual(session.pendingCodexComputerUseActivation?.id, activation)
        }
        await vm.test_codexCoordinator.shutdownCodexSession(session)
        withExtendedLifetime(workspace) {}
    }

    func testBindingInvalidationRetiresInputStateEvenWithoutOversightLinks() async {
        let fixture = makeFixture()
        let endpoint = fixture.observer.domainEndpoint
        let release = fixture.bridge.acceptLocalInput(for: endpoint)
        fixture.host.candidates.removeAll { $0.domainEndpoint == endpoint }
        await fixture.bridge.invalidateBinding(windowID: endpoint.windowID, tabID: endpoint.tabID)
        await release.value // A pending forward must not recreate state after retirement.
        XCTAssertEqual(fixture.bridge.captureWaitInput(for: endpoint).generation, 0)
    }

    func testAttentionCountReadDoesNotAcknowledgeAndLastUnlinkClearsIt() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("link admission failed") }
        let result = await fixture.bridge.requestAttention(
            targetEndpoint: fixture.target.domainEndpoint, observerSessionID: fixture.observer.sessionID
        )
        XCTAssertEqual(result, .accepted(hasWaitingOn: false))
        let before = try XCTUnwrap(passiveSnapshot(fixture))
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 1)
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 1)
        XCTAssertEqual(passiveSnapshot(fixture), before, "reading must not acknowledge, refresh or re-publish")
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.target.domainEndpoint), 0)
        let resolvedReference = await linkReference(fixture)
        let reference = try XCTUnwrap(resolvedReference)
        let stopped = await fixture.bridge.stopMonitorLink(
            observerSessionID: fixture.observer.sessionID, targetSessionID: fixture.target.sessionID,
            linkID: reference.linkID, generation: reference.generation
        )
        XCTAssertEqual(stopped, .stopped)
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.bridge.pendingAttentionOccurrenceCount(for: fixture.observer.domainEndpoint), 0)
    }

    func testSessionIDEditorRecoversUnchangedInputWhenTargetBecomesReady() async {
        let fixture = makeFixture()
        fixture.host.candidates = [fixture.observer]
        let editor = makeSessionIDEditor(fixture)
        defer { editor.unbind() }
        let raw = fixture.target.sessionID.uuidString
        editor.updateIdentifier(raw)
        XCTAssertNil(editor.preview)
        XCTAssertEqual(editor.validationMessage, AgentSessionLinkResolveFailure.notFound.uiMessage)

        fixture.host.candidates.append(makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID, hasLoadedPersistedState: false
        ))
        await refreshSessionIDEditorForReadiness(fixture, editor: editor)
        XCTAssertNil(editor.preview)
        XCTAssertEqual(editor.validationMessage, AgentSessionLinkResolveFailure.loading.uiMessage)

        fixture.host.candidates = [fixture.observer, fixture.target]
        await refreshSessionIDEditorForReadiness(fixture, editor: editor)
        XCTAssertEqual(editor.identifierText, raw)
        XCTAssertEqual(editor.preview?.sessionID, fixture.target.sessionID)
        XCTAssertEqual(editor.preview?.displayName, fixture.target.resolvedDisplayName)
        XCTAssertNil(editor.validationMessage)
        let inventory = await fixture.authority.links(forObserver: fixture.observer.sessionID)
        XCTAssertTrue(inventory.items.isEmpty, "Preview recovery must not grant oversight")
        fixture.host.candidates = [fixture.observer]
        await refreshSessionIDEditorForReadiness(fixture, editor: editor)
        XCTAssertNil(editor.preview, "Readiness loss must invalidate a stale successful preview")
    }

    func testOversightDeepLinkRoutingDoesNotChangeAuthorityUntilConfirm() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        try await router.route(url: oversightURL(fixture, action: "link"))
        XCTAssertEqual(model.rows.map(\.operation.action), [.link])
        XCTAssertNil(model.rows.first?.status)
        let reviewID = model.requestID
        try await router.route(url: oversightURL(fixture, action: "link", append: "&unknown=1"))
        XCTAssertEqual(model.requestID, reviewID)
        XCTAssertEqual(model.rows.map(\.operation.action), [.link])
        let beforeAdd = await linkReference(fixture)
        XCTAssertNil(beforeAdd)
        await model.confirm(model.requestID)
        let added = await linkReference(fixture)
        XCTAssertNotNil(added)
        XCTAssertEqual(model.rows.first?.status, "Linked.")

        try await router.route(url: oversightURL(fixture, action: "unlink"))
        XCTAssertEqual(model.rows.first?.reference, added)
        let beforeStop = await linkReference(fixture)
        XCTAssertEqual(beforeStop, added)
        await model.confirm(model.requestID)
        let stopped = await linkReference(fixture)
        XCTAssertNil(stopped)
        XCTAssertEqual(model.rows.first?.status, "Unlinked.")
    }

    func testOversightDeepLinkConfirmRefusesReboundOrClosedEndpoints() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        for replacement in [[fixture.observer], [fixture.observer, makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID
        )]] {
            fixture.host.candidates = [fixture.observer, fixture.target]
            try await router.route(url: oversightURL(fixture, action: "link"))
            fixture.host.candidates = replacement
            await model.confirm(model.requestID)
            let current = await linkReference(fixture)
            XCTAssertNil(current)
            XCTAssertEqual(model.rows.first?.status, "A session changed or closed. Open the request again.")
        }
    }

    func testOversightDeepLinkWarnsOfExistingAndProposedReverseLinks() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        let reverse = "&op=link:\(fixture.target.sessionID):\(fixture.observer.sessionID)"
        try await router.route(url: oversightURL(fixture, action: "link", append: reverse))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true, true])
        let replacedRequest = model.requestID
        let result = await fixture.bridge.addMonitorLink(observerEndpoint: fixture.target.domainEndpoint, targetEndpoint: fixture.observer.domainEndpoint)
        XCTAssertNil(result.failureMessage)
        try await router.route(url: oversightURL(fixture, action: "link"))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true])
        await model.confirm(replacedRequest)
        let forward = await linkReference(fixture)
        XCTAssertNil(forward)
    }

    func testOversightDeepLinkMutualBatchUsesAdvisoryWarnings() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        let reverse = "&op=link:\(fixture.target.sessionID):\(fixture.observer.sessionID)"
        try await router.route(url: oversightURL(fixture, action: "unlink", append: reverse))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [false, false])
        try await router.route(url: oversightURL(fixture, action: "link", append: reverse))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true, true])
        await model.confirm(model.requestID)
        XCTAssertEqual(model.rows.map(\.status), ["Linked.", "Linked."])
    }

    func testOversightDeepLinkRequiresFreshReviewWhenReverseLinkAppears() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        try await router.route(url: oversightURL(fixture, action: "link"))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [false])
        let reverse = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.target.domainEndpoint, targetEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertNil(reverse.failureMessage)
        await model.confirm(model.requestID)
        let before = await linkReference(fixture)
        XCTAssertNil(before)
        XCTAssertEqual(model.rows.first?.status, "A reverse link appeared. Open the request again to review it.")
        try await router.route(url: oversightURL(fixture, action: "unlink"))
        XCTAssertEqual(model.rows.map(\.warnsOfMutualLink), [true])
        XCTAssertEqual(model.rows.first?.status, "Not linked.")
        try await router.route(url: oversightURL(fixture, action: "link"))
        await model.confirm(model.requestID)
        let after = await linkReference(fixture)
        XCTAssertNotNil(after)
    }

    func testOversightDeepLinkDefersLatestPreviewUntilConfirmedBatchSettles() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        let link = try oversightURL(fixture, action: "link")
        let unlink = try oversightURL(fixture, action: "unlink")
        _ = await addLink(fixture)
        await router.route(url: unlink)
        let approved = model.requestID
        fixture.bridge.test_afterStopAdmission = {
            await router.route(url: unlink)
            await router.route(url: link)
            XCTAssertEqual(model.requestID, approved)
            XCTAssertTrue(model.applying)
        }
        await model.confirm(approved)
        fixture.bridge.test_afterStopAdmission = nil
        XCTAssertNotEqual(model.requestID, approved)
        XCTAssertFalse(model.applying)
        XCTAssertEqual(model.rows.map(\.operation.action), [.link])
        XCTAssertNil(model.rows.first?.status)
        let current = await linkReference(fixture)
        XCTAssertNil(current)
    }

    func testOversightDeepLinkUnloadedRowsStayDisabledAfterRestoration() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        fixture.host.candidates = []
        try await router.route(url: oversightURL(fixture, action: "link"))
        XCTAssertNotNil(model.rows.first?.status)
        fixture.host.candidates = [fixture.observer, fixture.target]
        await model.confirm(model.requestID)
        let current = await linkReference(fixture)
        XCTAssertNil(current)
    }

    func testOversightDeepLinkUnlinkRefusesSuccessorGrant() async throws {
        let fixture = makeFixture()
        let model = oversightModel(fixture)
        let router = oversightRoute(model: model)
        _ = await addLink(fixture)
        try await router.route(url: oversightURL(fixture, action: "unlink"))
        let before = try XCTUnwrap(model.rows.first?.reference)
        let retired = await fixture.bridge.stopMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint,
            expectedReference: before
        )
        XCTAssertEqual(retired, .stopped)
        _ = await addLink(fixture)
        let successor = await linkReference(fixture)
        XCTAssertNotNil(successor)
        XCTAssertNotEqual(successor, before)
        await model.confirm(model.requestID)
        let current = await linkReference(fixture)
        XCTAssertEqual(current, successor)
        XCTAssertEqual(model.rows.first?.status, "The link changed. Open the request again.")
    }

    func testOverseenProviderPermissionRemainsManualUntilExplicitResponse() async throws {
        let tabID = UUID()
        let controller = ApprovalRecordingCodexController()
        let viewModel = AgentModeViewModel(
            testWindowID: 92,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "Overseer response target"
        )
        defer { withExtendedLifetime(workspaceManager) {} }
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .codexExec
        session.codexController = controller
        let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
        let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Target",
            isWindowClosing: false
        ))
        let observer = makeCandidate(windowID: 91, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.linkExecutionRuntime
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
        let inventory = await authority.links(forObserver: observer.sessionID)
        guard let item = inventory.items.first(where: { $0.targetSessionID == target.sessionID }) else {
            return XCTFail("Expected the active link reference")
        }
        let reference = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)
        let targetEndpoint = target.domainEndpoint
        let permission = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(102))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "fresh"
        )
        session.enqueuePendingApproval(permission)
        // Let queued main-thread observation work settle. A linked session must leave a new
        // provider permission pending until an explicit one-time response.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(session.pendingApproval, permission)
        XCTAssertTrue(controller.recorder.events.isEmpty)

        let authorized = try await authorizedTarget(
            bridge,
            operation: .monitorRespond,
            observer: observer,
            target: target
        )
        let response = try await bridge.respondToInteraction(
            target: authorized,
            request: interactionRequest(permission.id, ["response": .string("accept")])
        )
        XCTAssertEqual(response, .responded(.submitted(kind: .approval, decision: "accept")))
        try await AsyncTestWait.waitUntil("explicit one-time provider response") {
            await MainActor.run { controller.recorder.events.count == 1 }
        }
        XCTAssertEqual(controller.recorder.events, ["102:accept"])
        XCTAssertNil(session.pendingApproval)

        let stopped = await bridge.stopMonitorLink(
            observerEndpoint: observer.domainEndpoint,
            targetEndpoint: targetEndpoint,
            expectedReference: reference
        )
        XCTAssertEqual(stopped, .stopped)
    }

    func testManagedPromptProjectionRedactsDetailLabelsButPreservesChoiceLabels() {
        let interaction = AgentRunMCPSnapshot.Interaction(
            id: UUID(), kind: .question, responseType: .decision,
            title: "api_key=private-title", prompt: "Choose", context: nil,
            allowsMultiple: nil,
            options: [.init(label: "continue", description: "token=private-description")],
            fields: [],
            details: [.init(label: "api_key=private-label", value: "secret=private-value", isCode: false)]
        )
        let projected = AgentSessionInteractionRuntime.overseerProjection(of: interaction)
        XCTAssertEqual(projected.options.map(\.label), ["continue"])
        XCTAssertFalse(projected.title?.contains("private-title") ?? false)
        XCTAssertFalse(projected.options.first?.description?.contains("private-description") ?? false)
        XCTAssertFalse(projected.details.first?.label.contains("private-label") ?? false)
        XCTAssertFalse(projected.details.first?.value.contains("private-value") ?? false)
    }

    func testTerminalWaitSurvivorFreezeAfterAuthorityHopReleasesNoState() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Expected an active link") }
        let target = try await authorizedTarget(
            fixture.bridge,
            operation: .monitorWait,
            observer: fixture.observer,
            target: fixture.target
        )
        let baseline = await fixture.bridge.terminalWaitSurvivingStates(leases: [target.lease])
        XCTAssertEqual(baseline.map(\.sessionID), [fixture.target.sessionID])

        fixture.bridge.test_afterTerminalWaitSurvivorAuthorityValidation = { [weak bridge = fixture.bridge] in
            bridge?.freezeForTermination()
        }
        let afterFreeze = await fixture.bridge.terminalWaitSurvivingStates(leases: [target.lease])
        XCTAssertTrue(fixture.bridge.isFrozenForShutdown)
        XCTAssertTrue(afterFreeze.isEmpty, "Termination after authority validation must fence survivor release")
    }

    func testManagedPromptProjectionBoundsAuthorizationWhitespaceAndRawOversize() throws {
        let whitespace = "Authorization:" + String(repeating: " ", count: 32 * 1024)
        let interaction = AgentRunMCPSnapshot.Interaction(
            id: UUID(), kind: .question, responseType: .text,
            title: nil, prompt: whitespace, context: nil, allowsMultiple: nil,
            options: [], fields: [], details: []
        )
        let start = ProcessInfo.processInfo.systemUptime
        let projected = AgentSessionInteractionRuntime.overseerProjection(of: interaction)
        XCTAssertEqual(projected.prompt, whitespace)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3)
        XCTAssertFalse(AgentSessionLinkPendingInteractionInspection.rawPromptExceedsWorkLimit(interaction))

        let oversized = AgentRunMCPSnapshot.Interaction(
            id: interaction.id, kind: interaction.kind, responseType: interaction.responseType,
            title: nil, prompt: String(repeating: "api_key=private-value ", count: 16 * 1024),
            context: nil, allowsMultiple: nil, options: [], fields: [], details: []
        )
        XCTAssertTrue(AgentSessionLinkPendingInteractionInspection.rawPromptExceedsWorkLimit(oversized))
        let stub = try XCTUnwrap(AgentSessionLinkPendingInteractionInspection.tooLarge(oversized).projectedObject())
        XCTAssertEqual(stub["manual_only_reason"], .string("too_large"))
        XCTAssertEqual(stub["interaction_id"], .string(interaction.id.uuidString))
        XCTAssertNil(stub["prompt"])
    }

    func testBindingTitlePublisherDropsPresenterBeforeSchedulingAndMatchesLatestActiveTab() async {
        // Negative control: the old notification-bearing chain retains the object even
        // when its eventual consumer is an unrelated window and ignores the event.
        let oldCenter = NotificationCenter()
        let oldDelivered = expectation(description: "Old notification chain delivered")
        let oldSubscription = oldCenter.publisher(for: .agentSessionBindingDidChange)
            .receive(on: RunLoop.main)
            .sink { _ in oldDelivered.fulfill() }
        weak var oldPresenter: AgentModeViewModel?
        let oldHost = { () -> AgentSessionRuntimeHost in
            let vm = AgentModeViewModel(
                testWindowID: 94,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
            )
            oldPresenter = vm
            oldCenter.post(name: .agentSessionBindingDidChange, object: vm)
            return vm.runtimeHost
        }()
        XCTAssertNotNil(oldPresenter, "The old scheduler queues the presenter-bearing Notification")
        await fulfillment(of: [oldDelivered], timeout: 2)
        oldSubscription.cancel()

        let center = NotificationCenter()
        let staleTabID = UUID()
        let latestTabID = UUID()
        var activeTabID = staleTabID
        var handledTabs: [UUID] = []
        var unrelatedHandled = 0
        var deliveredCount = 0
        let delivered = expectation(description: "Value targets delivered to both windows")
        delivered.expectedFulfillmentCount = 6
        let subscription = WindowState.sessionBindingTitleTargets(center: center).sink { target in
            deliveredCount += 1
            if target.matches(windowID: 94, activeTabID: activeTabID) { handledTabs.append(target.tabID) }
            delivered.fulfill()
        }
        let unrelated = WindowState.sessionBindingTitleTargets(center: center).sink { target in
            if target.matches(windowID: 93, activeTabID: latestTabID) { unrelatedHandled += 1 }
            delivered.fulfill()
        }
        defer { subscription.cancel()
            unrelated.cancel()
        }
        weak var presenter: AgentModeViewModel?
        let host = { () -> AgentSessionRuntimeHost in
            let vm = AgentModeViewModel(
                testWindowID: 94,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
            )
            presenter = vm
            for (windowID, tabID) in [(94, staleTabID), (94, latestTabID), (95, latestTabID)] {
                center.post(name: .agentSessionBindingDidChange, object: vm, userInfo: ["windowID": windowID, "tabID": tabID])
            }
            center.post(name: .agentSessionBindingDidChange, object: vm, userInfo: ["windowID": 94])
            return vm.runtimeHost
        }()
        defer { withExtendedLifetime((oldHost, host)) {} }
        XCTAssertEqual(deliveredCount, 0, "No main-runloop delivery occurred before the lifetime assertion")
        XCTAssertNil(presenter, "Even an unrelated window's queued title work must not retain a presenter")
        activeTabID = latestTabID
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(deliveredCount, 3, "Malformed targets are dropped before scheduling")
        XCTAssertEqual(handledTabs, [latestTabID], "Match the latest active tab at delivery, not at publication")
        XCTAssertEqual(unrelatedHandled, 0)
    }

    func testManagedRespondAnswersOnlyTheExactCurrentInteractionWithOneTimeDecisions() async throws {
        let tabID = UUID()
        let controller = ApprovalRecordingCodexController()
        weak var presenter: AgentModeViewModel?
        let (runtimeHost, workspaceManager, session, target) = try { () -> (AgentSessionRuntimeHost, WorkspaceManagerViewModel, AgentTabSession, AgentSessionLinkEndpointCandidate) in
            let viewModel = AgentModeViewModel(
                testWindowID: 94,
                testWorkspacePath: FileManager.default.currentDirectoryPath,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                },
                connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
                mcpServerEnabler: { true }
            )
            let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
                on: viewModel,
                tabID: tabID,
                name: "Managed target"
            )
            defer { withExtendedLifetime(workspaceManager) {} }
            let session = viewModel.session(for: tabID)
            session.selectedAgent = .codexExec
            session.codexController = controller
            let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
            let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
                tabID: tabID,
                sessionID: sessionID,
                tabName: "Target",
                isWindowClosing: false
            ))
            presenter = viewModel
            return (viewModel.runtimeHost, workspaceManager, session, target)
        }()
        defer { withExtendedLifetime((runtimeHost, workspaceManager)) {} }
        XCTAssertNil(presenter, "Managed input must not retain or call a presenter")
        let observer = makeCandidate(windowID: 93, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = runtimeHost.scope.linkExecution
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
        let inventory = await authority.links(forObserver: observer.sessionID)
        guard let item = inventory.items.first(where: { $0.targetSessionID == target.sessionID }) else {
            return XCTFail("Expected the active link reference")
        }
        let reference = DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)

        // A new managed link may address a prompt that was already waiting.
        let approval = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(201))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "pending-before-enable"
        )
        session.enqueuePendingApproval(approval)
        let readTarget = try await authorizedTarget(
            bridge,
            operation: .monitorPoll,
            observer: observer,
            target: target
        )
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        guard let inspection = projected?[target.sessionID],
              let interaction = inspection.interaction
        else { return XCTFail("Expected the pending approval to be visible once enabled") }
        XCTAssertEqual(interaction.id, approval.id)
        XCTAssertEqual(interaction.kind, .approval)
        XCTAssertNil(inspection.manualOnlyReason)
        // Only one-time decisions are offered to an observer.
        XCTAssertEqual(interaction.options.map(\.label), ["accept", "decline", "cancel"])

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let stale = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(UUID(), ["response": .string("accept")])
        )
        XCTAssertEqual(stale, .responded(.interactionMismatch(currentInteractionID: approval.id)))
        let sessionWide = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept_for_session")])
        )
        XCTAssertEqual(sessionWide, .responded(.manualOnly(.persistentDecision)))
        let nonsense = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("maybe")])
        )
        guard case .responded(.invalid) = nonsense else { return XCTFail("Expected invalid, got \(nonsense)") }
        XCTAssertTrue(controller.recorder.events.isEmpty, "no refused answer may reach the provider")
        XCTAssertEqual(session.pendingApproval, approval)

        let accepted = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept")])
        )
        XCTAssertEqual(accepted, .responded(.submitted(kind: .approval, decision: "accept")))
        // The Codex coordinator hands the response to the provider asynchronously.
        try await AsyncTestWait.waitUntil("one request-scoped provider response") {
            await MainActor.run { !controller.recorder.events.isEmpty }
        }
        XCTAssertEqual(controller.recorder.events, ["201:accept"], "one request-scoped accept, never session-wide")
        XCTAssertNil(session.pendingApproval)
        let replay = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(approval.id, ["response": .string("accept")])
        )
        XCTAssertEqual(replay, .responded(.noPendingInteraction), "a resolved prompt applies nothing twice")

        // Revocation at the final fence leaves this later prompt for the target's user.
        let later = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(202))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "revoked-mid-call"
        )
        session.enqueuePendingApproval(later)
        let queued = AgentApprovalRequest(
            requestID: .codex(.fixture(.int(203))),
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadID: "thread",
            turnID: "turn",
            itemID: "queued-behind-head"
        )
        session.enqueuePendingApproval(queued)
        let queuedResponse = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(queued.id, ["response": .string("accept")])
        )
        XCTAssertEqual(
            queuedResponse,
            .responded(.submitted(kind: .approval, decision: "accept")),
            "an exact queued approval remains answerable while the FIFO head stays visible"
        )
        try await AsyncTestWait.waitUntil("queued provider response") {
            await MainActor.run { controller.recorder.events.count == 2 }
        }
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later, "the non-head response must not consume the visible head")
        XCTAssertEqual(session.pendingApprovals, [later])
        let replacementTarget = makeCandidate(
            windowID: target.windowID,
            sessionID: target.sessionID,
            workspaceID: target.workspaceID,
            tabID: target.tabID,
            persistentBindingGeneration: target.persistentBindingGeneration,
            bindingTransitionGeneration: target.bindingTransitionGeneration + 1
        )
        host.candidates = [observer, replacementTarget]
        let turnedOver = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(later.id, ["response": .string("accept")])
        )
        XCTAssertEqual(turnedOver, .responded(.unavailable), "the final fence rejects endpoint turnover")
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later)
        host.candidates = [observer, target]
        // Revocation landing at the final fence applies nothing and leaves the prompt manual.
        host.beforeInteractionAuthorize = {
            _ = await bridge.stopMonitorLink(
                observerEndpoint: observer.domainEndpoint,
                targetEndpoint: target.domainEndpoint,
                expectedReference: reference
            )
        }
        let revoked = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(later.id, ["response": .string("accept")])
        )
        XCTAssertEqual(revoked, .responded(.unavailable))
        XCTAssertEqual(controller.recorder.events, ["201:accept", "203:accept"])
        XCTAssertEqual(session.pendingApproval, later)
        let afterStop = await bridge.authorizeTarget(
            operation: .monitorRespond,
            observerEndpoint: observer.domainEndpoint,
            targetSessionID: target.sessionID
        )
        XCTAssertEqual(authorizationFailure(afterStop), .denied)
    }

    /// An ACP request with no genuine one-time allow option withholds only `accept` from an observer.
    /// Decline (one-time reject or `cancelled`) and cancel stay request-scoped, so they stay answerable.
    func testACPApprovalWithoutOneTimeAllowWithholdsOnlyAcceptFromObserver() async throws {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 98,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "ACP target"
        )
        defer { withExtendedLifetime(workspaceManager) {} }
        let session = viewModel.session(for: tabID)
        let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
        let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Target",
            isWindowClosing: false
        ))
        let observer = makeCandidate(windowID: 97, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.linkExecutionRuntime
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }

        func acpApproval(_ id: String, oneTimeAllowAvailable: Bool) -> AgentApprovalRequest {
            AgentApprovalRequest(
                requestID: .acp(id),
                method: "session/request_permission",
                kind: .commandExecution,
                threadID: "acp-session",
                turnID: "acp-session",
                itemID: "tool-\(id)",
                overseerOneTimeAllowAvailable: oneTimeAllowAvailable,
                plainApproveAvailable: oneTimeAllowAvailable
            )
        }

        let restricted = acpApproval("no-once", oneTimeAllowAvailable: false)
        session.enqueuePendingApproval(restricted)
        let readTarget = try await authorizedTarget(bridge, operation: .monitorPoll, observer: observer, target: target)
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        let inspection = try XCTUnwrap(projected?[target.sessionID])
        XCTAssertNil(inspection.manualOnlyReason, "decline and cancel keep the prompt answerable")
        XCTAssertEqual(inspection.interaction?.options.map(\.label), ["decline", "cancel"])
        let object = try XCTUnwrap(inspection.projectedObject())
        XCTAssertEqual(object["respondable"], .bool(true))
        XCTAssertEqual(object["manual_only_reason"], .null)

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let accept = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(restricted.id, ["response": .string("accept")])
        )
        guard case .responded(.invalid) = accept else { return XCTFail("Expected invalid, got \(accept)") }
        XCTAssertEqual(session.pendingApproval, restricted, "a refused accept applies nothing")
        // Decline and cancel pass the observer policy and reach the ACP controller hop. This fixture
        // has no live ACP process, so that hop reports `unavailable` rather than a manual-only refusal.
        for decision in ["decline", "cancel"] {
            let outcome = try await bridge.respondToInteraction(
                target: sendTarget,
                request: interactionRequest(restricted.id, ["response": .string(decision)])
            )
            XCTAssertEqual(outcome, .responded(.unavailable), "\(decision) must not be refused as manual-only")
        }

        let open = acpApproval("once", oneTimeAllowAvailable: true)
        session.clearPendingApprovals()
        session.enqueuePendingApproval(open)
        let reprojected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        XCTAssertEqual(reprojected?[target.sessionID]?.interaction?.options.map(\.label), ["accept", "decline", "cancel"])
        XCTAssertNil(reprojected?[target.sessionID]?.manualOnlyReason)
    }

    func testQuestionRevealRequiresLiveInboundManage() async throws {
        let fixture = makeFixture()
        func revealCount(for candidate: AgentSessionLinkEndpointCandidate) async throws -> Int {
            var count = 0
            try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                interaction: makePresentationTestQuestion(),
                shouldRevealLocally: { true },
                hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: candidate.domainEndpoint) },
                reveal: { count += 1 }
            )
            return count
        }
        let unlinked = try await revealCount(for: fixture.target)
        XCTAssertEqual(unlinked, 1)
        guard case .added = await addLink(fixture), let reference = await linkReference(fixture) else {
            return XCTFail("Expected a live manage link")
        }
        await fixture.bridge.test_settleProjections()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let censusReads = fixture.host.candidateReadCount
        let managed = try await revealCount(for: fixture.target)
        XCTAssertEqual(managed, 0)
        XCTAssertEqual(fixture.host.candidateReadCount, censusReads, "Question presentation must not sweep candidates")
        let outboundOnly = try await revealCount(for: fixture.observer)
        XCTAssertEqual(outboundOnly, 1)
        let reboundTarget = makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID
        )
        fixture.host.candidates = [fixture.observer, reboundTarget]
        let rebound = try await revealCount(for: reboundTarget)
        XCTAssertEqual(rebound, 1)
        let disqualifiedObserver = makeCandidate(
            windowID: fixture.observer.windowID, sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID, tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration, isMCPControlled: true
        )
        fixture.host.candidates = [disqualifiedObserver, fixture.target]
        let disqualified = try await revealCount(for: fixture.target)
        XCTAssertEqual(disqualified, 1)
        fixture.host.candidates = [fixture.target]
        let missingObserver = try await revealCount(for: fixture.target)
        XCTAssertEqual(missingObserver, 1)
        fixture.host.candidates = [fixture.observer, fixture.target]
        await fixture.bridge.revokeLink(linkID: reference.linkID, generation: reference.generation)
        let revoked = try await revealCount(for: fixture.target)
        XCTAssertEqual(revoked, 1)
    }

    func testQuestionRevealAllowsObserveOnlyAndPreservesExistingSuppression() async throws {
        let fixture = makeFixture()
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint, capabilities: [.poll]
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .idle, board: .empty, idleForSend: true,
                pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("Watch-only activation failed") }
        var revealCount = 0
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { true },
            hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint) },
            reveal: { revealCount += 1 }
        )
        XCTAssertEqual(revealCount, 1)
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { false },
            hasIncomingManager: {
                XCTFail("Existing local suppression must short-circuit")
                return false
            },
            reveal: { XCTFail("Existing local suppression must not reveal") }
        )
    }

    func testQuestionPresentationReadsFullAccessWithdrawalWithoutReconciling() async throws {
        let fixture = makeFixture()
        let scopes = fixture.bridge.delegationScopes
        var fullAccess = true
        scopes.isGlobalAutoApproveEnabled = { fullAccess }
        let source = try XCTUnwrap(scopes.authorization.fullAccessLinkSource(observerSessionID: fixture.observer.sessionID))
        let installed = await fixture.authority.installScopeConsent(scopes.linkConsent)
        XCTAssertTrue(installed)
        guard case let .reserved(reservation, _) = await fixture.authority.reserveLink(
            observer: fixture.observer.domainEndpoint, target: fixture.target.domainEndpoint,
            capabilities: DomainAgentSessionLinkCapability.managed, sourceScopeID: source.id
        ), case .activated = await fixture.authority.activateLink(
            reservation: reservation, initialSnapshot: .init(
                sessionID: fixture.target.sessionID, displayName: "Worker", providerDisplayName: nil,
                status: .idle, board: .empty, idleForSend: true,
                pendingInteractionKind: nil, latestVisibleAssistantPreview: nil,
                visibleRowCount: 0, lastActivityAt: .distantPast
            ), sourcePublicationSequence: 1
        ) else { return XCTFail("Scoped activation failed") }
        let managed = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint)
        XCTAssertTrue(managed)
        fullAccess = false
        let disabled = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint)
        XCTAssertFalse(disabled)
        XCTAssertNotNil(scopes.liveScopeReadOnly(id: source.id), "Presentation must not reconcile the grant")
        fullAccess = true
        let child = makeCandidate(
            windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
            workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
            persistentBindingGeneration: fixture.target.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.target.bindingTransitionGeneration, isTopLevel: false
        )
        fixture.host.candidates = [fixture.observer, child]
        let childManaged = await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: child.domainEndpoint)
        XCTAssertTrue(childManaged)
    }

    func testQuestionRevealRechecksLocalStateAfterManagerLookup() async throws {
        var sameTarget = true
        try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
            interaction: makePresentationTestQuestion(),
            shouldRevealLocally: { sameTarget },
            hasIncomingManager: {
                sameTarget = false
                return false
            },
            reveal: { XCTFail("A replacement target must not receive a stale reveal") }
        )
    }

    func testQuestionRevealKeepsOversizedManagedQuestionsAvailableLocally() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("Expected a live manage link") }

        // A single question is represented in the prompt and in its answer field.
        for (prompt, expectedReveals) in [
            ("Continue?", 0),
            (String(repeating: "Could you confirm the scope? ", count: 1400), 1),
            (String(repeating: "Could you confirm the scope? ", count: 5000), 1)
        ] {
            var revealCount = 0
            try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                interaction: makePresentationTestQuestion(prompt),
                shouldRevealLocally: { true },
                hasIncomingManager: { await fixture.bridge.hasIncomingManagerForQuestion(targetEndpoint: fixture.target.domainEndpoint) },
                reveal: { revealCount += 1 }
            )
            XCTAssertEqual(revealCount, expectedReveals, "Unexpected local reveal count for a question of size \(prompt.utf8.count)")
        }
    }

    func testManagedRespondAnswersAMultipleChoiceQuestionAndKeepsSecretsAndHookTrustManual() async throws {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 96,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let workspaceManager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "Question target"
        )
        defer { withExtendedLifetime(workspaceManager) {} }
        let session = viewModel.session(for: tabID)
        let sessionID = try installRestoredFixtureBinding(session, in: viewModel)
        let target = try XCTUnwrap(viewModel.agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: "Target",
            isWindowClosing: false
        ))
        let observer = makeCandidate(windowID: 95, displayName: "Overseer")
        let host = FakeEndpointHost()
        host.candidates = [observer, target]
        host.interactionRuntime = viewModel.linkExecutionRuntime
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bridge.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        guard case .added = await bridge.addMonitorLink(
            observerSessionID: observer.sessionID,
            rawTargetSessionID: target.sessionID.uuidString
        ) else { return XCTFail("Expected an exact live link") }
        let interaction = AgentAskUserInteraction(
            title: "Pick a scope",
            questions: [AgentAskUserQuestion(
                id: "scope",
                question: "Which files should be included?",
                options: [AgentAskUserOption(label: "Changed only"), AgentAskUserOption(label: "All relevant")],
                allowsMultiple: false,
                allowsCustom: false
            )]
        )
        let questionTarget = try viewModel.resolveAgentSessionLifecycleMutationTarget(
            tabID: tabID, expectedSessionID: sessionID, intent: .askUser
        )
        var preparedPresentation = false
        var revealCount = 0
        let answered = Task { @MainActor in
            try await viewModel.askUserInteraction(
                target: questionTarget, interaction: interaction,
                preparePresentation: { command in
                    XCTAssertTrue(command.isCurrent)
                    preparedPresentation = true
                    try await MCPAskUserToolProvider.revealAgentQuestionIfNeeded(
                        interaction: interaction,
                        shouldRevealLocally: { command.isCurrent },
                        hasIncomingManager: { await bridge.hasIncomingManagerForQuestion(targetEndpoint: target.domainEndpoint) },
                        reveal: { revealCount += 1 }
                    )
                }
            )
        }
        try await AsyncTestWait.waitUntil("the question to be pending") {
            await MainActor.run { session.askUserContinuation != nil }
        }
        XCTAssertTrue(preparedPresentation)
        XCTAssertEqual(revealCount, 0, "Managed questions must not activate the target")

        let readTarget = try await authorizedTarget(
            bridge,
            operation: .monitorPoll,
            observer: observer,
            target: target
        )
        let projected = await bridge.pendingInteractionsForObservation(leases: [readTarget.lease])
        guard let inspection = projected?[target.sessionID],
              let visible = inspection.interaction
        else { return XCTFail("Expected the pending question to be visible") }
        XCTAssertEqual(visible.kind, .question)
        XCTAssertEqual(visible.fields.first?.options.map(\.label), ["Changed only", "All relevant"])
        XCTAssertNil(inspection.manualOnlyReason)

        let sendTarget = try await authorizedTarget(bridge, operation: .monitorRespond, observer: observer, target: target)
        let result = try await bridge.respondToInteraction(
            target: sendTarget,
            request: interactionRequest(interaction.id, ["answers": .object(["scope": .string("All relevant")])])
        )
        XCTAssertEqual(result, .responded(.submitted(kind: .question, decision: "answered")))
        let answer = try await answered.value
        XCTAssertEqual(answer.answersByQuestionID["scope"]?.answers, ["All relevant"])
        XCTAssertNil(session.pendingAskUser)

        // Policy that keeps prompts with the target's own user, independent of provider.
        let secret = AgentRunMCPSnapshot.Interaction(
            id: UUID(),
            kind: .userInput,
            responseType: .structured,
            title: nil,
            prompt: "Token?",
            context: nil,
            allowsMultiple: nil,
            options: [],
            fields: [.init(id: "token", prompt: "Token?", isSecret: true, allowsOther: false, options: [])],
            details: []
        )
        XCTAssertEqual(viewModel.interactionRuntime.overseerManualOnlyReason(for: secret, session: session), .secretInput)
        let hook = AgentRunMCPSnapshot.Interaction(
            id: UUID(),
            kind: .hookApproval,
            responseType: .decision,
            title: nil,
            prompt: nil,
            context: nil,
            allowsMultiple: nil,
            options: [],
            fields: [],
            details: []
        )
        XCTAssertEqual(viewModel.interactionRuntime.overseerManualOnlyReason(for: hook, session: session), .hookApproval)
    }

    // MARK: - Add and synchronous seed

    func testWaitingOnIsSelfScopedAppStampedBoundedReplaceableAndClearable() async throws {
        let fixture = makeFixture()
        _ = await addLink(fixture)

        let didSet = await fixture.bridge.setWaitingOn(
            summary: "  blocked\n" + String(repeating: "é", count: 300),
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didSet)
        let first = try XCTUnwrap(fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint])
        XCTAssertEqual(first.declaredAt, Date(timeIntervalSince1970: 1000))
        XCTAssertLessThanOrEqual(first.summary.utf8.count, 280)
        XCTAssertFalse(first.summary.contains("\n"))

        let didReplace = await fixture.bridge.setWaitingOn(
            summary: "review approval",
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didReplace)
        XCTAssertEqual(
            fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint]?.summary,
            "review approval"
        )

        let didClear = await fixture.bridge.setWaitingOn(
            summary: nil,
            for: fixture.target.domainEndpoint
        )
        XCTAssertTrue(didClear)
        XCTAssertNil(fixture.host.waitingOnByEndpoint[fixture.target.domainEndpoint])

        let unrelated = makeCandidate(windowID: 3)
        fixture.host.candidates.append(unrelated)
        let unrelatedResult = await fixture.bridge.setWaitingOn(
            summary: "no link",
            for: unrelated.domainEndpoint
        )
        XCTAssertFalse(unrelatedResult)
    }

    func testAddSeedsTheFirstLinkBeforeItBecomesAuthorizable() async throws {
        let fixture = makeFixture()
        let outcome = await addLink(fixture)
        guard case .added = outcome else { return XCTFail("expected added, got \(outcome)") }

        // The very first authorized poll must already see a seeded snapshot; there is no window in
        // which an active link exists with no target state.
        let rawState = await pollState(fixture)
        let state = try XCTUnwrap(rawState)
        XCTAssertEqual(state.snapshot.sessionID, fixture.target.sessionID)
        XCTAssertEqual(state.snapshot.latestVisibleAssistantPreview, "seeded")
        XCTAssertEqual(state.snapshot.displayName, "Build API")
        XCTAssertFalse(state.waitCursor.isEmpty)
    }

    func testEndpointDriftAfterFinalAwaitRefusesBeforeSeeding() async {
        let fixture = makeFixture()
        fixture.bridge.test_beforeSynchronousSeed = {
            fixture.host.candidates = [fixture.observer]
        }
        let outcome = await addLink(fixture)
        XCTAssertEqual(outcome, .failed(.rebinding))
        XCTAssertEqual(fixture.host.observationSnapshotCalls[fixture.target.sessionID, default: 0], 0)
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
    }

    func testSeedFailureRollsBackTheReservationAndLeavesNoActiveLink() async {
        let fixture = makeFixture()
        // Rebind after reservation, preserving the UUID but replacing the exact incarnation.
        fixture.bridge.test_beforeSynchronousSeed = {
            fixture.host.candidates = [fixture.observer, self.makeCandidate(
                windowID: fixture.target.windowID, sessionID: fixture.target.sessionID,
                workspaceID: fixture.target.workspaceID, tabID: fixture.target.tabID,
                displayName: "Replacement"
            )]
        }
        let outcome = await addLink(fixture)
        XCTAssertEqual(outcome, .failed(.rebinding))
        let snapshot = await fixture.authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
        let observed1 = await pollState(fixture)
        XCTAssertNil(observed1)
    }

    func testMalformedSelfAndChildTargetsAreRejectedWithSpecificReasons() async {
        let fixture = makeFixture()

        let malformed = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: "not-a-uuid"
        )
        XCTAssertEqual(malformed, .failed(.malformedIdentifier))

        let selfMonitor = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: fixture.observer.sessionID.uuidString
        )
        XCTAssertEqual(selfMonitor, .failed(.selfMonitor))

        let child = makeCandidate(windowID: 3, isTopLevel: false)
        fixture.host.candidates = [fixture.observer, child]
        let childOutcome = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: child.sessionID.uuidString
        )
        XCTAssertEqual(childOutcome, .failed(.childSession))

        let observed2 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed2, 0)
    }

    func testPreviewAndObserverNameUseBoundedReadsAndKeepTheTargetsLocation() throws {
        let fixture = makeFixture()
        let host = fixture.host
        let observer = fixture.observer
        let target = fixture.target
        host.candidates += (3 ... 32).map { makeCandidate(windowID: $0) }
        let scans = host.candidateReadCount
        let visits = host.boundedCandidateVisits

        let preview = try fixture.bridge.resolveTargetCandidate(
            observerSessionID: observer.sessionID, rawTargetSessionID: target.sessionID.uuidString,
            existingOutboundTargetIDs: []
        ).get()
        XCTAssertEqual(preview.domainEndpoint, target.domainEndpoint)
        XCTAssertEqual(preview.locationLabel, "worktree/main")
        XCTAssertEqual(host.lastUUIDIncludesLocation, true)
        XCTAssertEqual(fixture.bridge.liveCandidateDisplayName(for: observer.domainEndpoint), "Planning")
        XCTAssertEqual(host.lastExactIncludesLocation, false)
        XCTAssertEqual(host.candidateReadCount, scans)
        XCTAssertEqual(host.boundedCandidateVisits - visits, 2)
    }

    func testAmbiguousTargetIsNeverSilentlyResolved() async {
        let fixture = makeFixture()
        let duplicate = makeCandidate(windowID: 3, sessionID: fixture.target.sessionID)
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]
        let observed3 = await addLink(fixture)
        XCTAssertEqual(observed3, .failed(.ambiguous))
        let observed4 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed4, 0)
    }

    func testDuplicatePairReturnsTheExistingLinkWithoutASecondGeneration() async {
        let fixture = makeFixture()
        guard case let .added(firstLinkID, _) = await addLink(fixture) else {
            return XCTFail("first add failed")
        }
        let second = await addLink(fixture)
        XCTAssertEqual(second, .alreadyLinked(linkID: firstLinkID, targetSessionID: fixture.target.sessionID))
        let observed5 = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(observed5, 1)
    }

    func testExactAddSelectsPresentedIncarnationsAmidDuplicateUUIDsAndIsIdempotent() async throws {
        let fixture = makeFixture()
        let duplicateObserver = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning duplicate"
        )
        let duplicateTarget = makeCandidate(
            windowID: 4,
            sessionID: fixture.target.sessionID,
            displayName: "Build API duplicate"
        )
        fixture.host.candidates = [
            duplicateObserver,
            duplicateTarget,
            fixture.observer,
            fixture.target
        ]

        let first = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )
        guard case let .added(linkID, _) = first else {
            return XCTFail("exact add failed: \(first)")
        }
        let exactInputs = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        let item = try XCTUnwrap(exactInputs.outbound.items.first)
        XCTAssertEqual(item.linkID, linkID)
        XCTAssertEqual(
            exactInputs.outboundTargetEndpoints[linkID],
            fixture.target.domainEndpoint
        )
        let duplicateObserverInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateObserver.domainEndpoint
        )
        let duplicateTargetInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateTarget.domainEndpoint
        )
        XCTAssertTrue(duplicateObserverInputs.outbound.items.isEmpty)
        XCTAssertTrue(duplicateTargetInputs.inbound.items.isEmpty)

        let repeated = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )
        XCTAssertEqual(
            repeated,
            .alreadyLinked(
                linkID: linkID,
                targetSessionID: fixture.target.sessionID
            )
        )
        let afterRepeated = await fixture.authority.projectionInputs(
            forEndpoint: fixture.observer.domainEndpoint
        )
        XCTAssertEqual(afterRepeated.outbound.items.first?.generation, item.generation)
        let activeCount = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 1)
    }

    func testExactAddRevalidatesObserverEligibilityBeforeMutatingAuthority() async {
        let fixture = makeFixture()
        let deniedObserver = makeCandidate(
            windowID: fixture.observer.windowID,
            sessionID: fixture.observer.sessionID,
            workspaceID: fixture.observer.workspaceID,
            tabID: fixture.observer.tabID,
            persistentBindingGeneration: fixture.observer.persistentBindingGeneration,
            bindingTransitionGeneration: fixture.observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: fixture.observer.displayName ?? "Planning"
        )
        XCTAssertEqual(deniedObserver.domainEndpoint, fixture.observer.domainEndpoint)
        fixture.host.candidates = [deniedObserver, fixture.target]

        let outcome = await fixture.bridge.addMonitorLink(
            observerEndpoint: fixture.observer.domainEndpoint,
            targetEndpoint: fixture.target.domainEndpoint
        )

        XCTAssertEqual(
            outcome,
            .rejected(message: AgentSessionLinkEndpointEligibility.roleDeniedReason)
        )
        let activeCount = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 0)
    }

    func testExactAddRevokesWhenObserverEligibilityDriftsDuringTailAwait() async {
        let authority = makeAuthority()
        let host = FakeEndpointHost()
        let observer = makeCandidate(windowID: 1, displayName: "Planning")
        let target = makeCandidate(windowID: 2, displayName: "Build API")
        let deniedObserver = makeCandidate(
            windowID: observer.windowID,
            sessionID: observer.sessionID,
            workspaceID: observer.workspaceID,
            tabID: observer.tabID,
            persistentBindingGeneration: observer.persistentBindingGeneration,
            bindingTransitionGeneration: observer.bindingTransitionGeneration,
            roleAllowsOutboundMonitoring: false,
            displayName: observer.displayName ?? "Planning"
        )
        host.candidates = [observer, target]
        let bridge = AgentSessionLinkRuntimeBridge(
            authority: authority,
            host: host,
            toolAdvertisementInvalidator: { sessionID in
                guard sessionID == target.sessionID else { return }
                await MainActor.run {
                    host.candidates = [deniedObserver, target]
                }
            }
        )

        let outcome = await bridge.addMonitorLink(
            observerEndpoint: observer.domainEndpoint,
            targetEndpoint: target.domainEndpoint
        )

        XCTAssertEqual(outcome, .failed(.rebinding))
        let activeCount = await authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 0, "tail drift must revoke the grant before Add reports failure")
    }

    func testForkInheritanceMintsFreshDirectLinksWithoutTransitiveTargetsAndIsIdempotent() async throws {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        let transitiveTarget = makeCandidate(windowID: 4, displayName: "Transitive target")
        fixture.host.candidates = [fixture.observer, fixture.target, child, transitiveTarget]

        guard case let .added(parentLinkID, _) = await addLink(fixture) else {
            return XCTFail("parent add failed")
        }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.target.sessionID,
            rawTargetSessionID: transitiveTarget.sessionID.uuidString
        ) else {
            return XCTFail("transitive setup add failed")
        }

        let first = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(
            first,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 1,
                alreadyLinkedCount: 0,
                skippedCount: 0
            )
        )
        let childInputs = await fixture.authority.projectionInputs(forEndpoint: child.domainEndpoint)
        XCTAssertEqual(childInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        XCTAssertTrue(childInputs.inbound.items.isEmpty)
        let childLinkID = try XCTUnwrap(childInputs.outbound.items.first?.linkID)
        XCTAssertNotEqual(childLinkID, parentLinkID, "Inheritance must mint a fresh grant reference.")
        XCTAssertFalse(
            childInputs.outbound.items.contains { $0.targetSessionID == transitiveTarget.sessionID },
            "Only the parent's direct outbound inventory is inherited."
        )
        XCTAssertFalse(
            childInputs.outbound.items.contains { $0.targetSessionID == fixture.observer.sessionID },
            "Handoff does not synthesize a child-to-parent link."
        )

        let repeated = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )
        XCTAssertEqual(
            repeated,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 0,
                alreadyLinkedCount: 1,
                skippedCount: 0
            )
        )
        let repeatedInventory = await fixture.authority.links(forObserver: child.sessionID)
        XCTAssertEqual(repeatedInventory.items.count, 1)
        XCTAssertEqual(repeatedInventory.items.first?.linkID, childLinkID)
    }

    func testForkInheritanceUsesTheCapturedExactParentWhenItsSessionUUIDIsDuplicated() async {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        fixture.host.candidates = [fixture.observer, fixture.target, child]
        guard case .added = await addLink(fixture) else { return XCTFail("parent add failed") }
        let duplicateParent = makeCandidate(
            windowID: 4,
            sessionID: fixture.observer.sessionID,
            displayName: "Duplicate parent incarnation"
        )
        fixture.host.candidates.append(duplicateParent)

        let summary = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(
            summary,
            AgentSessionLinkForkInheritanceSummary(
                consideredCount: 1,
                addedCount: 1,
                alreadyLinkedCount: 0,
                skippedCount: 0
            )
        )
        let childInputs = await fixture.authority.projectionInputs(forEndpoint: child.domainEndpoint)
        XCTAssertEqual(childInputs.outbound.items.map(\.targetSessionID), [fixture.target.sessionID])
        let duplicateInputs = await fixture.authority.projectionInputs(
            forEndpoint: duplicateParent.domainEndpoint
        )
        XCTAssertTrue(duplicateInputs.outbound.items.isEmpty)
    }

    func testForkInheritanceSkipsAnAmbiguousFrozenTargetAndContinuesBestEffort() async {
        let fixture = makeFixture()
        let child = makeCandidate(windowID: 3, displayName: "Handoff child")
        let secondTarget = makeCandidate(windowID: 4, displayName: "Second target")
        fixture.host.candidates = [fixture.observer, fixture.target, child, secondTarget]
        guard case .added = await addLink(fixture) else { return XCTFail("first parent add failed") }
        guard case .added = await fixture.bridge.addMonitorLink(
            observerSessionID: fixture.observer.sessionID,
            rawTargetSessionID: secondTarget.sessionID.uuidString
        ) else {
            return XCTFail("second parent add failed")
        }

        let duplicate = makeCandidate(
            windowID: 5,
            sessionID: fixture.target.sessionID,
            displayName: "Ambiguous replacement"
        )
        fixture.host.candidates.append(duplicate)

        let summary = await fixture.bridge.inheritActiveOutboundTargets(
            from: fixture.observer.domainEndpoint,
            to: child.domainEndpoint
        )

        XCTAssertEqual(summary.consideredCount, 2)
        XCTAssertEqual(summary.addedCount, 1)
        XCTAssertEqual(summary.alreadyLinkedCount, 0)
        XCTAssertEqual(summary.skippedCount, 1)
        let childInventory = await fixture.authority.links(forObserver: child.sessionID)
        XCTAssertEqual(childInventory.items.map(\.targetSessionID), [secondTarget.sessionID])
    }

    // MARK: - Observation ownership

    func testSecondObserverJoinsWithoutReinstallingTargetObservation() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)

        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed: \(second)") }

        // Activation-time `installsTargetObservation` is the authority: the joining observer must not
        // install a second observation or a second publication chain.
        XCTAssertEqual(fixture.host.installCountsBySession[fixture.target.sessionID], 1)
        let observed6 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed6, 1)
    }

    /// Regression: a joining observer must not overwrite the installing chain's dedupe state.
    ///
    /// `activateLink` deliberately ignores the seed of an activation that joins an existing target
    /// record. Recording that ignored seed as "already published" made the installing chain's next
    /// rebuild compare equal and be dropped, so `change_sequence` never advanced and every `poll` and
    /// `wait` stayed on the pre-join snapshot until an unrelated mutation.
    func testJoiningObserverDoesNotSuppressTheTargetsNextPublication() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]
        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)
        XCTAssertEqual(seeded.snapshot.status, .idle)

        // The target moves on *before* the second observer joins, so the seed the joining activation
        // computes is strictly newer than what the authority stored.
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
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed: \(second)") }

        // The installing chain now rebuilds the same live state it had while the join happened.
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(
            updated.snapshot.status,
            .running,
            "The joining observer's ignored seed must not mask the installing chain's publication"
        )
        XCTAssertGreaterThan(
            updated.changeSequence,
            seeded.changeSequence,
            "A stranded dedupe value freezes change_sequence and strands every parked wait"
        )
        let rawJoined = await pollState(fixture, observer: secondObserver)
        let joined = try XCTUnwrap(rawJoined)
        XCTAssertEqual(joined.snapshot.status, .running)
    }

    /// Regression: monitor authority is endpoint-bound, so a duplicate live incarnation of the
    /// granted observer session UUID inherits nothing.
    func testDuplicateObserverIncarnationInheritsNoGrantAdvertisementOrPublication() async {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window holds the same session UUID: a different tab, a different persistent
        // binding, and no grant of its own.
        let duplicate = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]

        let authorized = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: duplicate.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertEqual(authorized.failure, .denied)
        let duplicateInventory = await fixture.bridge
            .inventory(forObserverEndpoint: duplicate.domainEndpoint)
        XCTAssertEqual(duplicateInventory.failure, .denied)
        let duplicateAdvertised = await fixture.bridge
            .hasActiveOutboundLink(observerEndpoint: duplicate.domainEndpoint)
        XCTAssertFalse(duplicateAdvertised)

        // The granted incarnation is unaffected: the duplicate's denial must not revoke anything.
        let granted = await fixture.bridge.authorizeTarget(
            operation: .monitorPoll,
            observerEndpoint: fixture.observer.domainEndpoint,
            targetSessionID: fixture.target.sessionID
        )
        XCTAssertNotNil(granted.success)

        // Publication is addressed to exact incarnations, so the duplicate is never handed the
        // granted incarnation's rows or its agent-facing prompt inventory.
        await fixture.bridge.test_settleProjections()
        XCTAssertEqual(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]?
                .outbound.map(\.targetSessionID),
            [fixture.target.sessionID],
            "The granted incarnation still renders its own outbound row"
        )
        // The sparse pass does not publish authoritative empty inventories to untouched rows.
        // Exercise the real UI default, rather than treating a missing publication as an empty one.
        let displayed = AgentModeViewModel.monitorPillProps(
            sessionID: duplicate.sessionID,
            published: fixture.host.publishedPropsByEndpoint[duplicate.domainEndpoint],
            eligibility: duplicate.eligibilityInput,
            roleAllowsOutboundMonitoring: duplicate.roleAllowsOutboundMonitoring
        )
        XCTAssertEqual(displayed.outbound.count, 0, "A duplicate must render no inherited outbound rows")
        XCTAssertEqual(displayed.inbound.count, 0, "The UI default must not invent another incarnation's inbound rows")
        XCTAssertEqual(fixture.bridge.sidebarOversightSummary(for: duplicate.domainEndpoint)?.linkedObserverCount, 0)
        XCTAssertNil(fixture.host.publishedPropsByEndpoint[duplicate.domainEndpoint], "Reading UI defaults must not authoritatively project an unlinked row")
        XCTAssertNil(fixture.host.publishedInventoriesByEndpoint[duplicate.domainEndpoint], "UI defaults must never publish an agent inventory")
    }

    func testObservationIsTornDownOnlyAfterTheLastInboundLink() async {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        fixture.host.candidates = [fixture.observer, fixture.target, secondObserver]

        guard case .added = await addLink(fixture) else { return XCTFail("first add failed") }
        let second = await fixture.bridge.addMonitorLink(
            observerSessionID: secondObserver.sessionID,
            rawTargetSessionID: fixture.target.sessionID.uuidString
        )
        guard case .added = second else { return XCTFail("second add failed") }

        guard let first = await linkReference(fixture),
              let other = await linkReference(fixture, observer: secondObserver.sessionID)
        else { return XCTFail("missing link references") }

        await fixture.bridge.revokeLink(linkID: first.linkID, generation: first.generation)
        XCTAssertNotNil(
            fixture.host.liveObservations[fixture.target.sessionID],
            "observation torn down while another inbound link remained"
        )

        await fixture.bridge.revokeLink(linkID: other.linkID, generation: other.generation)
        XCTAssertNil(fixture.host.liveObservations[fixture.target.sessionID])
        let observed7 = await fixture.authority.snapshot().observedTargetCount
        XCTAssertEqual(observed7, 0)
    }

    // MARK: - Serialized publication

    func testObservationPublishesMonotonicallyAndAdvancesChangeSequence() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)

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

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(updated.snapshot.status, .running)
        XCTAssertFalse(updated.snapshot.idleForSend)
        XCTAssertGreaterThan(updated.changeSequence, seeded.changeSequence)
    }

    func testARepublishAfterReinstallIsNeverRejectedAsStale() async throws {
        // The source publication sequence is never reset per target record, so a chain that is torn
        // down and reinstalled continues above the previous high-water mark.
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        guard let first = await linkReference(fixture) else { return XCTFail("missing link") }
        await fixture.bridge.revokeLink(linkID: first.linkID, generation: first.generation)
        guard case .added = await addLink(fixture) else { return XCTFail("re-add failed") }

        let rawSeeded = await pollState(fixture)
        let seeded = try XCTUnwrap(rawSeeded)
        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .awaitingUser,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: .approval,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 9,
            lastActivityAt: Date(timeIntervalSince1970: 300)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let rawUpdated = await pollState(fixture)
        let updated = try XCTUnwrap(rawUpdated)
        XCTAssertEqual(updated.snapshot.status, .awaitingUser)
        XCTAssertEqual(updated.snapshot.pendingInteractionKind, .approval)
        XCTAssertGreaterThan(updated.changeSequence, seeded.changeSequence)
    }

    /// Regression: a second live incarnation of the *target's* session UUID must not revoke the
    /// granted link.
    ///
    /// Publication used to resolve its target with an exactly-one-UUID-match lookup, so opening a
    /// duplicate incarnation anywhere in the process made that lookup ambiguous, and the bridge read
    /// the ambiguity as `.targetIdentityDrift` and revoked a link that had not drifted at all.
    func testDuplicateTargetIncarnationDoesNotRevokeTheGrantedLink() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Another window opens the same session UUID. The granted incarnation is untouched.
        let duplicate = makeCandidate(
            windowID: fixture.target.windowID + 10,
            sessionID: fixture.target.sessionID,
            displayName: "Build API (duplicate)"
        )
        fixture.host.candidates = [fixture.observer, fixture.target, duplicate]

        fixture.host.snapshotOverrides[fixture.target.sessionID] = DomainAgentSessionObservationSnapshot(
            sessionID: fixture.target.sessionID,
            displayName: "Build API",
            providerDisplayName: "Codex CLI",
            status: .running,
            board: .empty,
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "still here",
            visibleRowCount: 4,
            lastActivityAt: Date(timeIntervalSince1970: 400)
        )
        fixture.host.fireObservation(for: fixture.target.sessionID)
        await fixture.bridge.test_settleProjections()

        let activeLinks = await fixture.authority.snapshot().activeLinkCount
        XCTAssertEqual(activeLinks, 1, "a duplicate incarnation is not drift")
        let rawState = await pollState(fixture)
        let state = try XCTUnwrap(rawState)
        XCTAssertEqual(
            state.snapshot.status,
            .running,
            "the granted incarnation must keep publishing through the duplicate's lifetime"
        )
    }

    /// Regression: projection peers are resolved by exact incarnation, not by first-wins session UUID.
    ///
    /// With a `[sessionID: candidate]` map an arbitrary incarnation won, so an outbound row could
    /// show a duplicate's provider/location/status and an inbound row a duplicate's name.
    func testProjectionRowsDescribeTheGrantedIncarnationNotADuplicate() async throws {
        let fixture = makeFixture()
        guard case .added = await addLink(fixture) else { return XCTFail("add failed") }

        // Duplicates of *both* endpoints, each with deliberately different renderable facts.
        var duplicateTarget = makeCandidate(
            windowID: fixture.target.windowID + 10,
            sessionID: fixture.target.sessionID,
            displayName: "Build API (duplicate)"
        )
        duplicateTarget = AgentSessionLinkEndpointCandidate(
            windowID: duplicateTarget.windowID,
            workspaceID: duplicateTarget.workspaceID,
            tabID: duplicateTarget.tabID,
            sessionID: duplicateTarget.sessionID,
            persistentBindingGeneration: duplicateTarget.persistentBindingGeneration,
            bindingTransitionGeneration: duplicateTarget.bindingTransitionGeneration,
            isTopLevel: true,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            isClosing: false,
            isMCPControlled: false,
            isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true,
            displayName: "Build API (duplicate)",
            providerDisplayName: "Claude Code",
            locationLabel: "worktree/duplicate",
            restorationReadiness: duplicateTarget.restorationReadiness
        )
        let duplicateObserver = makeCandidate(
            windowID: fixture.observer.windowID + 10,
            sessionID: fixture.observer.sessionID,
            displayName: "Planning (duplicate)"
        )
        // Ordered so a first-wins UUID map would pick the duplicates.
        fixture.host.candidates = [duplicateObserver, duplicateTarget, fixture.observer, fixture.target]
        await fixture.bridge.test_settleProjections()

        let observerProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]
        )
        let outbound = try XCTUnwrap(observerProps.outbound.first)
        XCTAssertEqual(
            outbound.providerDisplayName,
            "Codex CLI",
            "the row must describe the granted target incarnation"
        )
        XCTAssertEqual(outbound.locationLabel, "worktree/main")
        XCTAssertEqual(outbound.lastActivityAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(
            outbound.targetRoute,
            AgentSessionDeepLinkRoute(
                windowID: fixture.target.windowID,
                workspaceID: fixture.target.workspaceID,
                tabID: fixture.target.tabID,
                sessionID: fixture.target.sessionID
            )
        )

        let targetProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint]
        )
        XCTAssertEqual(
            targetProps.inbound.first?.displayName,
            "Planning",
            "the inbound row must name the granted observer incarnation"
        )
    }

    func testTargetMenuProjectsMultipleLinkedObserversAndExactPeerEndpoints() async throws {
        let fixture = makeFixture()
        let secondObserver = makeCandidate(windowID: 3, displayName: "Docs")
        let availableObserver = makeCandidate(windowID: 4, displayName: "Review")
        fixture.host.candidates = [
            fixture.observer,
            fixture.target,
            secondObserver,
            availableObserver
        ]
        guard case .added = await addLink(fixture),
              case .added = await fixture.bridge.addMonitorLink(
                  observerSessionID: secondObserver.sessionID,
                  rawTargetSessionID: fixture.target.sessionID.uuidString
              ), case .added = await fixture.bridge.addMonitorLink(
                  observerEndpoint: availableObserver.domainEndpoint,
                  targetEndpoint: fixture.observer.domainEndpoint
              )
        else {
            return XCTFail("setup links failed")
        }
        await fixture.bridge.test_settleProjections()

        let targetProps = try XCTUnwrap(
            fixture.host.publishedPropsByEndpoint[fixture.target.domainEndpoint]
        )
        let menu = try XCTUnwrap(fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint))
        XCTAssertEqual(menu.targetEndpoint, fixture.target.domainEndpoint)
        XCTAssertEqual(
            Set(menu.linkedObservers.map(\.observerEndpoint)),
            [fixture.observer.domainEndpoint, secondObserver.domainEndpoint]
        )
        XCTAssertEqual(menu.availableObservers.map(\.observerEndpoint), [availableObserver.domainEndpoint])
        XCTAssertTrue(menu.linkedObservers.allSatisfy { option in
            guard case .linked(_, peerCurrentlyEligible: true) = option.relationship else {
                return false
            }
            return true
        })
        XCTAssertEqual(Set(targetProps.inbound.map(\.observerEndpoint)), [
            fixture.observer.domainEndpoint,
            secondObserver.domainEndpoint
        ])
        XCTAssertEqual(
            fixture.host.publishedPropsByEndpoint[fixture.observer.domainEndpoint]?
                .outbound.first?.targetEndpoint,
            fixture.target.domainEndpoint
        )
    }

    func testRepeatedCreatorRowReadsDoNotDiscoverCandidates() async throws {
        let viewModel = AgentModeViewModel(
            testWindowID: 92,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let tabID = UUID()
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Row read fixture")
        defer { withExtendedLifetime(manager) {} }
        let session = viewModel.session(for: tabID)
        let sessionID = try XCTUnwrap(viewModel.test_ensureSessionBoundToTab(session))
        let creator = makeCandidate(windowID: 93, displayName: "Remote creator")
        session.createdByOverseerSessionID = creator.sessionID
        let host = FakeEndpointHost()
        host.candidates = [creator]
        host.creatorNameConsumers = [viewModel]
        AgentSessionLinkRuntimeBridge.shared.attach(host: host)
        defer { WindowStatesManager.shared.attachAgentSessionLinkBridge() }
        AgentSessionLinkRuntimeBridge.shared.noteCandidateReadinessChanged()
        await AgentSessionLinkRuntimeBridge.shared.test_settleMonitorProjectionRefresh()
        let readsBefore = host.candidateReadCount
        for _ in 0 ..< 100 {
            XCTAssertEqual(viewModel.agentSidebarLaneCreator(tabID: tabID, expectedSessionID: sessionID)?.label, "Remote creator")
            XCTAssertEqual(viewModel.agentSidebarLaneCreator(
                tabID: tabID,
                expectedSessionID: sessionID,
                names: viewModel.sidebarCreatorDisplayNames,
                archived: true
            )?.sessionID, creator.sessionID)
        }
        XCTAssertEqual(
            host.candidateReadCount,
            readsBefore,
            "Settled row reads must not enumerate app-wide candidates"
        )
    }

    func testCreatorNameSourceRenameCloseAndReappearanceArePresentationOnly() async {
        let fixture = makeFixture()
        fixture.host.laneProvenance[fixture.target.domainEndpoint] = fixture.observer.sessionID
        await fixture.bridge.test_settleProjections() // Install the initial coherent catalog, as attach does.
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        let reads = fixture.host.candidateReadCount
        fixture.bridge.noteCreatorNameSourceChanged(windowID: fixture.observer.windowID, sources: [
            fixture.observer.tabID: .init(
                workspaceID: fixture.observer.workspaceID,
                sessionID: fixture.observer.sessionID,
                name: "  Renamed creator  "
            )
        ])
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Renamed creator")
        XCTAssertEqual(fixture.host.candidateReadCount, reads, "A name delta must not reconstruct candidates")
        // Close immediately, before a deferred rebuild can see the renamed source.
        fixture.host.candidates = [fixture.target]
        fixture.bridge.noteTopologyMayHaveChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.host.creatorNameSnapshot[fixture.observer.sessionID], "Renamed creator")
        XCTAssertEqual(
            fixture.bridge.sidebarOversightMenu(for: fixture.target.domainEndpoint)?.createdByLabel,
            "Renamed creator"
        )
        XCTAssertTrue(fixture.host.publishedPromptInventories.isEmpty)
        let replacement = makeCandidate(
            windowID: 3,
            sessionID: fixture.observer.sessionID,
            displayName: "Live replacement"
        )
        fixture.host.candidates = [replacement, fixture.target]
        fixture.bridge.noteCandidateReadinessChanged()
        await fixture.bridge.test_settleMonitorProjectionRefresh()
        XCTAssertEqual(fixture.host.creatorNameSnapshot[replacement.sessionID], "Live replacement")
    }
}

/// Uses the existing fake endpoint host with the production shared bridge/authority. The native
/// adapters' final synchronous consume therefore cannot be replaced by an always-true test hook.
@MainActor
final class AgentSessionLinkTransportLocalInputFixture {
    let viewModel: AgentModeViewModel
    let host = AgentSessionLinkRuntimeBridgeTests.FakeEndpointHost()
    let bridge = AgentSessionLinkRuntimeBridge.shared
    let observer: DomainAgentSessionLinkEndpointIdentity
    let target: AgentSessionLinkEndpointCandidate
    private var tick: TimeInterval = 1000
    private var lastBaseline: AgentSessionLinkPromptRenderResult?

    private init(viewModel: AgentModeViewModel, observer: DomainAgentSessionLinkEndpointIdentity) {
        self.viewModel = viewModel
        self.observer = observer
        func candidate(_ endpoint: DomainAgentSessionLinkEndpointIdentity, name: String) -> AgentSessionLinkEndpointCandidate {
            let readiness: AgentSessionRestorationReadiness
            if let generation = endpoint.persistentBindingGeneration {
                let token = AgentSessionRestorationBindingToken(
                    bindingIdentity: AgentPersistentSessionBindingIdentity(
                        tabID: endpoint.tabID, sessionID: endpoint.sessionID, generation: generation
                    ),
                    bindingTransitionGeneration: endpoint.bindingTransitionGeneration
                )
                readiness = .authoritative(token, .persistedPayloadApplied)
            } else {
                readiness = .unbound
            }
            return .init(
                windowID: endpoint.windowID,
                workspaceID: endpoint.workspaceID,
                tabID: endpoint.tabID,
                sessionID: endpoint.sessionID,
                persistentBindingGeneration: endpoint.persistentBindingGeneration,
                bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
                isTopLevel: true,
                hasLoadedPersistedState: true,
                bindingTransitionInProgress: false,
                isClosing: false,
                isMCPControlled: false,
                isMCPOriginated: false,
                roleAllowsOutboundMonitoring: true,
                displayName: name,
                providerDisplayName: "Fake",
                locationLabel: nil,
                restorationReadiness: readiness
            )
        }
        target = candidate(.init(
            windowID: 702,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        ), name: "Alpha")
        host.candidates = [candidate(observer, name: "Delta"), target]
        host.promptViewModel = viewModel
        host.localInputIndexes[target.domainEndpoint] = .init()
    }

    static func install(on viewModel: AgentModeViewModel, session: AgentTabSession) async throws -> AgentSessionLinkTransportLocalInputFixture {
        // These tests exercise existing manually permitted transports, not automatic scheduling.
        // Explicit fixture state prevents a saved default from launching a competing fake run.
        session.oversight.autoWakeOnUpdates = false
        session.oversight.retirePeriodicScheduling()
        let endpoint = try XCTUnwrap(viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID))
        let fixture = AgentSessionLinkTransportLocalInputFixture(viewModel: viewModel, observer: endpoint)
        fixture.bridge.attach(host: fixture.host)
        guard case .added = await fixture.bridge.addMonitorLink(observerSessionID: endpoint.sessionID, rawTargetSessionID: fixture.target.sessionID.uuidString) else {
            throw NSError(domain: "LocalInputTransportFixture", code: 1)
        }
        await fixture.status(.running)
        return fixture
    }

    func status(_ status: DomainAgentSessionLinkStatus) async {
        tick += 1
        host.snapshotOverrides[target.sessionID] = .init(
            sessionID: target.sessionID,
            displayName: "Alpha",
            providerDisplayName: "Fake",
            status: status,
            board: .empty,
            idleForSend: status == .idle,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: "Summary complete.",
            visibleRowCount: Int(tick),
            lastActivityAt: Date(timeIntervalSince1970: tick)
        )
        host.fireObservation(for: target.sessionID)
        await bridge.test_settleProjections()
    }

    func correction(_ text: String) async {
        await status(.running)
        host.localInputIndexes[target.domainEndpoint]?.settle(.user(text, sequenceIndex: Int(tick), userInputOrigin: .localComposer), at: Int(tick))
        await status(.idle)
        if let inventory = host.publishedPromptInventories[observer.sessionID], let snapshot = host.publishedPassiveNoticesByEndpoint[observer] {
            lastBaseline = AgentSessionLinkPrompts.rendered(.init(membershipKind: nil, inventory: inventory, passiveNotices: snapshot))
            XCTAssertNotNil(bridge.localInputDecoration(observer: observer, inventory: inventory, baseline: lastBaseline!))
        } else { XCTFail("Expected an existing selected status entry") }
    }

    func assertConsumed(file: StaticString = #filePath, line: UInt = #line) throws {
        let inventory = try XCTUnwrap(host.publishedPromptInventories[observer.sessionID], file: file, line: line)
        // Acceptance may have removed the row. Probe the frozen real baseline so this cannot pass
        // vacuously simply because the status receipt was accepted.
        let baseline = try XCTUnwrap(lastBaseline, file: file, line: line)
        XCTAssertNil(bridge.localInputDecoration(observer: observer, inventory: inventory, baseline: baseline), file: file, line: line)
    }

    func cleanup() async {
        let links = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.links(forObserver: observer.sessionID)
        for link in links.items {
            await bridge.revokeLink(linkID: link.linkID, generation: link.generation)
        }
        WindowStatesManager.shared.attachAgentSessionLinkBridge()
        await bridge.test_settleProjections()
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
