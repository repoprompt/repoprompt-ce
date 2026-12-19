import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared

enum MCPRunCatalogObservationOrigin: Equatable {
    case completeList, invalidation, syntheticDebug, retirement
}

struct MCPRunCatalogSocketIncarnation: Hashable {
    let connectionID: UUID
    let connectionIdentity: ObjectIdentifier
    let lifecycleGeneration: UInt64
}

struct MCPRunCatalogListReceipt: Equatable {
    let socket: MCPRunCatalogSocketIncarnation
    let runID: UUID
}

struct MCPRunCatalogObservation: Equatable {
    let origin: MCPRunCatalogObservationOrigin
    let runID: UUID
    let observerEndpoint: DomainAgentSessionLinkEndpointIdentity?
    let connectionID: UUID?
    let routingAuthorityGeneration: UInt64?
    let connectionLifecycleGeneration: UInt64?
    let hasAgentSessionLink: Bool?
    let hasAnyActiveLink: Bool?
    let hasActiveOutboundLink: Bool?
    let expectedSurface: Data?
    let returnedSurface: Data?
    let returnedCatalog: [String: [MCP.Tool]]?
    let offerInputs: MCPRunCatalogOfferInputs?
    let offerExpiresAt: Date?
    let projectionRevision: UInt64

    var routeToken: AgentSessionLinkRunCatalogRouteToken? {
        guard let observerEndpoint,
              let connectionID,
              let routingAuthorityGeneration,
              let connectionLifecycleGeneration
        else { return nil }
        return AgentSessionLinkRunCatalogRouteToken(
            runID: runID,
            observerEndpoint: observerEndpoint,
            connectionID: connectionID,
            routingAuthorityGeneration: routingAuthorityGeneration,
            connectionLifecycleGeneration: connectionLifecycleGeneration
        )
    }

    var projection: AgentSessionLinkRunCatalogProjection {
        AgentSessionLinkRunCatalogProjection(
            runID: runID,
            routeToken: routeToken,
            projectionRevision: projectionRevision,
            hasAgentSessionLink: hasAgentSessionLink,
            hasAnyActiveLink: hasAnyActiveLink,
            hasActiveOutboundLink: hasActiveOutboundLink,
            expectedSurface: expectedSurface,
            returnedSurface: returnedSurface,
            returnedCatalog: returnedCatalog,
            offerInputs: offerInputs,
            offerExpiresAt: offerExpiresAt
        )
    }
}

struct MCPRunCatalogWaiter {
    let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    let minimumRevision: UInt64
    let continuation: CheckedContinuation<AgentSessionLinkRunCatalogWaitOutcome, Never>
    var timeoutTask: Task<Void, Never>?
}

struct MCPToolSchemaCacheKey: Hashable {
    let name: String
    let purpose: MCPRunPurpose
    let agentSessionLinkSurface: AgentSessionLinkToolSurface
    let routeProjection: MCPRouteToolSupport.ToolProjection?
    let offersOwnedSubagentCleanup: Bool
}

struct MCPAntigravityListAdmissionToken: Equatable {
    let socket: MCPRunCatalogSocketIncarnation
    let runID: UUID
    let routingGeneration: UInt64
    let admissionRevision: UUID
}

struct MCPToolListChangedDeliveryState {
    var isSending = false
    var hasPendingOrdinary = false
    var pendingForcedCount = 0
    var drainTask: Task<Void, Never>?
}

struct MCPToolListChangedDeliveryQueue {
    enum NextStep {
        case sendForced
        case sendOrdinary
        case idle
    }

    private var statesByIncarnation: [MCPRunCatalogSocketIncarnation: MCPToolListChangedDeliveryState] = [:]

    mutating func enqueue(
        for incarnation: MCPRunCatalogSocketIncarnation,
        force: Bool,
        startDrain: () -> Task<Void, Never>
    ) -> Task<Void, Never> {
        var state = statesByIncarnation[incarnation] ?? MCPToolListChangedDeliveryState()
        if force {
            state.pendingForcedCount += 1
        } else {
            state.hasPendingOrdinary = true
        }
        if let existingTask = state.drainTask {
            statesByIncarnation[incarnation] = state
            return existingTask
        }
        let task = startDrain()
        state.drainTask = task
        statesByIncarnation[incarnation] = state
        return task
    }

    mutating func takeNextStep(for incarnation: MCPRunCatalogSocketIncarnation) -> NextStep {
        guard var state = statesByIncarnation[incarnation] else { return .idle }
        let shouldSendForced = state.pendingForcedCount > 0
        let shouldSendOrdinary = !shouldSendForced && state.hasPendingOrdinary
        guard shouldSendForced || shouldSendOrdinary else {
            statesByIncarnation.removeValue(forKey: incarnation)
            return .idle
        }
        // Clear pending state BEFORE awaiting send so invalidations arriving during
        // delivery schedule one follow-up rather than being lost.
        if shouldSendForced {
            state.pendingForcedCount -= 1
        } else {
            state.hasPendingOrdinary = false
        }
        state.isSending = true
        statesByIncarnation[incarnation] = state
        return shouldSendForced ? .sendForced : .sendOrdinary
    }

    mutating func finishSend(for incarnation: MCPRunCatalogSocketIncarnation, isCurrent: Bool) -> Bool {
        guard var postState = statesByIncarnation[incarnation] else { return false }
        postState.isSending = false
        guard isCurrent else {
            statesByIncarnation.removeValue(forKey: incarnation)
            return false
        }
        if postState.pendingForcedCount > 0 || postState.hasPendingOrdinary {
            statesByIncarnation[incarnation] = postState
            return true
        }
        statesByIncarnation.removeValue(forKey: incarnation)
        return false
    }

    mutating func remove(for incarnation: MCPRunCatalogSocketIncarnation) {
        statesByIncarnation.removeValue(forKey: incarnation)
    }

    mutating func cancel(connectionID: UUID) {
        let matching = statesByIncarnation.keys.filter { $0.connectionID == connectionID }
        for incarnation in matching {
            if let removed = statesByIncarnation.removeValue(forKey: incarnation) {
                removed.drainTask?.cancel()
            }
        }
    }

    mutating func cancelAll() {
        let deliveries = statesByIncarnation
        statesByIncarnation.removeAll()
        for state in deliveries.values {
            state.drainTask?.cancel()
        }
    }

    func pendingForcedCount(for connectionID: UUID) -> Int {
        statesByIncarnation.reduce(0) { partial, entry in
            entry.key.connectionID == connectionID ? partial + entry.value.pendingForcedCount : partial
        }
    }

    func drainTasks(for connectionID: UUID?) -> [Task<Void, Never>] {
        statesByIncarnation.compactMap { incarnation, state in
            if let connectionID, incarnation.connectionID != connectionID {
                return nil
            }
            return state.drainTask
        }
    }
}

enum MCPToolListBroadcastScoping {
    static func normalizedScopedWindows(_ affectedWindowIDs: Set<Int>?) -> Set<Int>? {
        guard let affectedWindowIDs, !affectedWindowIDs.isEmpty else { return nil }
        return affectedWindowIDs
    }

    static func connectionWindowID(explicit: Int?, resolved: Int?) -> Int? {
        if let explicit, let resolved, explicit != resolved {
            return nil
        }
        return explicit ?? resolved
    }

    static func runTargetWindowID(
        policyWindow: Int?,
        runWindow: Int?,
        observedWindow: Int?,
        connectionWindows: () -> Set<Int>
    ) -> Int? {
        if let policyWindow, let runWindow, policyWindow != runWindow {
            return nil
        }
        if let resolved = policyWindow ?? runWindow {
            return resolved
        }
        if let observedWindow {
            return observedWindow
        }
        let windows = connectionWindows()
        return windows.count == 1 ? windows.first : nil
    }
}

enum MCPAntigravityListAdmissionPolicy {
    static func admittedClientName(
        clientID: String?,
        identityContext: ServerNetworkManager.ConnectionIdentityContext?
    ) -> String? {
        if let clientID {
            return clientID
        }
        if let identityContext, identityContext.hasHandshake {
            return identityContext.clientName
        }
        return nil
    }

    static func verify(
        incarnation: MCPRunCatalogSocketIncarnation,
        isCurrentSocket: Bool,
        admittedClientName: String?,
        runID: UUID?,
        isAdmittedPolicyRun: Bool,
        routingGeneration: UInt64?,
        revocationFenceGeneration: UInt64?,
        admissionRevision: UUID?,
        observedPeerPID: Int?,
        ownsRouteRegistration: Bool,
        hasVerifiedPIDAncestry: (String, UUID, Int) -> Bool,
        hasVerifiedTicketOwnership: (String, UUID, Int) -> Bool
    ) -> MCPAntigravityListAdmissionToken? {
        guard isCurrentSocket,
              let antigravityFamily = AgentProviderKind.antigravity.mcpClientNameHint,
              let admittedClientName,
              MCPClientIdentity.sameFamily(admittedClientName, antigravityFamily),
              let runID,
              isAdmittedPolicyRun,
              let routingGeneration,
              revocationFenceGeneration != routingGeneration,
              let admissionRevision,
              let observedPeerPID,
              observedPeerPID > 1,
              ownsRouteRegistration
        else { return nil }
        guard hasVerifiedPIDAncestry(antigravityFamily, runID, observedPeerPID)
            || hasVerifiedTicketOwnership(antigravityFamily, runID, observedPeerPID)
        else { return nil }
        return MCPAntigravityListAdmissionToken(
            socket: incarnation,
            runID: runID,
            routingGeneration: routingGeneration,
            admissionRevision: admissionRevision
        )
    }

    static func validateOutcome(
        _ outcome: MCPToolListAdmissionPacer.Outcome,
        notReadyDetail: String
    ) throws {
        switch outcome {
        case .immediate, .paced, .overflowBypass, .maxWaitBypass:
            return
        case .cancelled:
            throw CancellationError()
        case .dropped:
            throw MCPError.internalError(notReadyDetail)
        }
    }
}

#if DEBUG
    struct MCPToolListDebugHooks {
        var beforeToolListChangedSend: (@Sendable (UUID) async -> Void)?
        var beforeAntigravityPacerWait: (@Sendable (UUID, UUID) async -> Void)?
        var beforeConnectionTerminate: (@Sendable (UUID) async -> Void)?
    }
#endif
