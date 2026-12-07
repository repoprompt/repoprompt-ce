import Foundation
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime

/// Configurable `AgentSessionLinkEndpointHost` test double shared across oversight lifecycle,
/// persistence transaction, launch coordinator, and presentation-refresh suites.
@MainActor
final class TestAgentSessionLinkEndpointHost: AgentSessionLinkEndpointHost {
    var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)?
    var candidates: [AgentSessionLinkEndpointCandidate] = [] {
        didSet {
            byEndpoint = Dictionary(
                candidates.map { ($0.domainEndpoint, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            bySession = Dictionary(grouping: candidates, by: \.sessionID)
        }
    }

    private var byEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:]
    private var bySession: [UUID: [AgentSessionLinkEndpointCandidate]] = [:]

    var descriptors: [AgentSessionLinkComposeTabDescriptor] = []
    var discovery: [AgentSessionLinkDiscoveryState] = []
    var topology: AgentSessionOversightRestoreTopologyState
    var laneCreatorByEndpoint: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:]

    var beforeUUIDCensus: ((Set<UUID>) -> Void)?
    var onToolAdvertisementInvalidation: ((UUID) -> Void)?
    var hydrationHandler: ((Set<UUID>) -> Void)?

    var publishedPropsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps] = [:]
    var publishedInventoriesByEndpoint:
        [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPromptInventory] = [:]
    private(set) var publishedPresentations: [AgentSessionOversightPersistencePresentation] = []
    private(set) var hydrationRequests: [Set<UUID>] = []

    private(set) var projectionCount = 0
    private(set) var inventoryPublicationCount = 0
    private(set) var passiveNoticePublicationCount = 0
    private(set) var observationSnapshotCount = 0
    private(set) var boundedCandidateVisits = 0
    private(set) var fullCandidateVisits = 0
    private(set) var candidateCallCount = 0
    private(set) var providerTaskRequests = 0

    private let defaultAssistantPreview: String?
    private let defaultVisibleRowCount: Int
    private let transcriptPageFailure: AgentSessionLinkReadUnavailableReason
    private let usesLiveCandidateLiveness: Bool
    private let sendBlockedOutcome: AgentSessionLinkSendTransactionOutcome
    private let compactBlockedOutcome: AgentSessionLinkSendTransactionOutcome

    init(
        topology: AgentSessionOversightRestoreTopologyState = .pending,
        defaultAssistantPreview: String? = nil,
        defaultVisibleRowCount: Int = 0,
        transcriptPageFailure: AgentSessionLinkReadUnavailableReason = .endpointInvalidated,
        usesLiveCandidateLiveness: Bool = false,
        sendBlockedOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.shuttingDown),
        compactBlockedOutcome: AgentSessionLinkSendTransactionOutcome = .blocked(.endpointInvalidated)
    ) {
        self.topology = topology
        self.defaultAssistantPreview = defaultAssistantPreview
        self.defaultVisibleRowCount = defaultVisibleRowCount
        self.transcriptPageFailure = transcriptPageFailure
        self.usesLiveCandidateLiveness = usesLiveCandidateLiveness
        self.sendBlockedOutcome = sendBlockedOutcome
        self.compactBlockedOutcome = compactBlockedOutcome
    }

    func agentSessionLinkLaneProvenance(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> UUID? {
        laneCreatorByEndpoint[endpoint]
    }

    func agentSessionLinkRequestRestorationHydration(sessionIDs: Set<UUID>) {
        hydrationRequests.append(sessionIDs)
        hydrationHandler?(sessionIDs)
    }

    func agentSessionLinkCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeLocation _: Bool
    ) -> AgentSessionLinkEndpointCandidate? {
        let candidate = byEndpoint[endpoint]
        boundedCandidateVisits += candidate == nil ? 0 : 1
        return candidate
    }

    func agentSessionLinkCandidates(
        forSessionIDs sessionIDs: Set<UUID>,
        includeLocation _: Bool
    ) -> [UUID: [AgentSessionLinkEndpointCandidate]] {
        beforeUUIDCensus?(sessionIDs)
        return Dictionary(uniqueKeysWithValues: sessionIDs.map { id in
            let matches = bySession[id] ?? []
            boundedCandidateVisits += matches.count
            return (id, matches)
        })
    }

    func agentSessionLinkCandidates(includeLocation _: Bool) -> [AgentSessionLinkEndpointCandidate] {
        candidateCallCount += 1
        fullCandidateVisits += candidates.count
        return candidates
    }

    func agentSessionLinkComposeTabDescriptors() -> [AgentSessionLinkComposeTabDescriptor] {
        descriptors
    }

    func agentSessionLinkDiscoveryStates() -> [AgentSessionLinkDiscoveryState] {
        discovery
    }

    func agentSessionLinkRestoreTopologyState() -> AgentSessionOversightRestoreTopologyState {
        topology
    }

    func agentSessionLinkPublishPersistencePresentation(
        _ presentation: AgentSessionOversightPersistencePresentation
    ) {
        publishedPresentations.append(presentation)
    }

    func agentSessionLinkObservationSnapshot(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> DomainAgentSessionObservationSnapshot {
        observationSnapshotCount += 1
        return DomainAgentSessionObservationSnapshot(
            sessionID: candidate.sessionID,
            displayName: candidate.displayName,
            providerDisplayName: candidate.providerDisplayName,
            status: .idle,
            board: .empty,
            idleForSend: true,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: defaultAssistantPreview,
            visibleRowCount: defaultVisibleRowCount,
            lastActivityAt: Date(timeIntervalSince1970: 100)
        )
    }

    func agentSessionLinkStatusProjection(
        for _: AgentSessionLinkEndpointCandidate
    ) -> AgentSessionLinkStatusProjection? {
        AgentSessionLinkStatusProjection(status: .idle, pendingInteractionKind: nil)
    }

    func agentSessionLinkInstallObservation(
        for _: AgentSessionLinkEndpointCandidate,
        onChange _: @escaping @MainActor () -> Void
    ) -> AgentSessionLinkObservationToken? {
        AgentSessionLinkObservationToken {}
    }

    func agentSessionLinkPublishProjection(
        _ props: AgentMonitorPillProps,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        projectionCount += 1
        publishedPropsByEndpoint[endpoint] = props
    }

    func agentSessionLinkPublishPromptInventory(
        _ inventory: AgentSessionLinkPromptInventory,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        inventoryPublicationCount += 1
        publishedInventoriesByEndpoint[endpoint] = inventory
    }

    func agentSessionLinkPublishPassiveStatusNotices(
        _: AgentSessionLinkPassiveStatusNotices.Snapshot,
        to _: DomainAgentSessionLinkEndpointIdentity
    ) {
        passiveNoticePublicationCount += 1
    }

    func agentSessionLinkWithholdPromptInventory(
        for _: DomainAgentSessionLinkEndpointIdentity
    ) -> UInt64? {
        nil
    }

    func agentSessionLinkReleasePromptInventoryHold(
        _: UInt64?,
        for _: DomainAgentSessionLinkEndpointIdentity,
        publishing _: AgentSessionLinkPromptInventory?
    ) {}

    func agentSessionLinkTranscriptPage(
        for _: AgentSessionLinkEndpointCandidate,
        anchor _: AgentSessionLinkTranscriptAnchor?,
        direction _: AgentSessionLinkReadDirectionInput,
        maxItems _: Int,
        maxOutputBytes _: Int,
        readerSessionID _: UUID?
    ) async -> Result<AgentSessionLinkTranscriptPage, AgentSessionLinkReadUnavailableReason> {
        .failure(transcriptPageFailure)
    }

    func agentSessionLinkSendLiveness(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkSendLiveness {
        guard usesLiveCandidateLiveness else {
            return .unavailable
        }
        let live = candidates.map(\.domainEndpoint)
        return AgentSessionLinkSendLiveness(
            observerEndpointIsLive: live.contains(observer),
            targetEndpointIsLive: live.contains(target),
            targetWindowIsClosing: false
        )
    }

    func agentSessionLinkPerformSend(
        to _: AgentSessionLinkEndpointCandidate,
        request _: AgentSessionLinkSendRequest,
        liveness _: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization _: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        providerTaskRequests += 1
        return sendBlockedOutcome
    }

    func agentSessionLinkPerformCompact(
        to _: AgentSessionLinkEndpointCandidate,
        request _: AgentSessionLinkCompactRequest,
        liveness _: @escaping AgentSessionLinkSendLivenessProbe,
        commitAuthorization _: @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkSendTransactionOutcome {
        compactBlockedOutcome
    }
}

/// Thread-safe write-failure gate for oversight intent-store tests so setup writes can succeed
/// before failing the specific write under test.
final class TestOversightWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = false

    var failsNextWrites: Bool {
        get { lock.withLock { shouldFail } }
        set { lock.withLock { shouldFail = newValue } }
    }

    func check() throws {
        if failsNextWrites {
            throw CocoaError(.fileWriteOutOfSpace)
        }
    }
}
