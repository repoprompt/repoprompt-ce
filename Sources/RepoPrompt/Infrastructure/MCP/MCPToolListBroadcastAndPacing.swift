import Foundation
import MCP
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared

enum MCPRunCatalogObservationOrigin: Equatable {
    case completeList, invalidation, syntheticDebug, retirement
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

/// Pacing belongs to the currently admitted run and helper. The client label alone
/// cannot distinguish a managed helper from an external client.
struct MCPAntigravityListAdmissionToken: Equatable {
    let socket: MCPRunCatalogSocketIncarnation
    let runID: UUID
    let routingGeneration: UInt64
    let admissionRevision: UUID

    static func resolve(
        _ socket: MCPRunCatalogSocketIncarnation,
        on manager: isolated ServerNetworkManager,
        notReady: String
    ) throws -> Self? {
        let id = socket.connectionID
        let identity = manager.identityContextByConnection[id]
        guard manager.runCatalogSocketIsCurrent(socket),
              let family = AgentProviderKind.antigravity.mcpClientNameHint,
              let client = manager.clientIDByConnection[id] ?? (identity?.hasHandshake == true ? identity?.clientName : nil),
              MCPClientIdentity.sameFamily(client, family),
              let run = manager.runIDByConnectionID[id],
              let policy = manager.runPolicyStateByRunID[run],
              let pid = manager.bootstrapObservedPeerPIDByConnectionID[id], pid > 1
        else { return nil }

        let expected = manager.expectedAgentPIDs(for: family)
            .intersection(manager.expectedAgentPIDs(for: family, runID: run))
        let verifiedPID = !expected.isEmpty && manager.isAncestor(expectedPIDs: expected, ofPid: pid_t(pid))
        if !verifiedPID {
            guard let ticket = manager.bootstrapRunBindingTicketByConnectionID[id],
                  let owner = policy.cleanupReceipt,
                  manager.isCurrentTicket(ticket, receipt: owner),
                  let key = manager.connections[id]?.capabilityToken ?? manager.capabilityTokenByConnection[id],
                  manager.connectionIDBySessionToken[key] == id,
                  let affinity = manager.preferredLiveRunAffinity(for: family, sessionKey: key),
                  affinity.runID == run, let helper = affinity.ticketOwner,
                  helper.policyID == owner.policyID, helper.helperPID == pid
            else { return nil }
        }

        // Installation stages the run mapping before it commits. Reuse the same
        // authority as dispatch both before reserving and after suspension.
        guard let route = manager.authoritativeRunRouteActorSnapshot(
            runID: run, connectionID: id, windowID: policy.windowID, tabID: policy.tabID
        ), route.connectionLifecycleGeneration == socket.lifecycleGeneration,
        route.connectionIdentity == socket.connectionIdentity,
        let generation = manager.runRoutingAuthorityGenerationByRunID[run],
        policy.cleanupReceipt.map({ $0.routeOwner == nil || manager.ownsRunRegistration($0) }) ?? true
        else { throw MCPError.internalError(notReady) }
        return Self(socket: socket, runID: run, routingGeneration: generation, admissionRevision: policy.admissionRevision)
    }

    func admit(on manager: isolated ServerNetworkManager, notReady: String) async throws {
        let pacer = manager.antigravityToolListPacer
        let outcome: MCPToolListAdmissionPacer.Outcome
        switch pacer.reserve(connectionID: socket.connectionID, runID: runID) {
        case let .resolved(resolved):
            outcome = resolved
        case let .pending(ticket):
            #if DEBUG
                if let beforeWait = manager.toolListDebugHooks.beforeAntigravityPacerWait {
                    await beforeWait(socket.connectionID, runID)
                }
            #endif
            outcome = await pacer.wait(for: ticket)
        }
        try Task.checkCancellation()
        switch outcome {
        case .immediate, .paced, .overflowBypass, .maxWaitBypass:
            guard try Self.resolve(socket, on: manager, notReady: notReady) == self else {
                throw MCPError.internalError(notReady)
            }
        case .cancelled:
            throw CancellationError()
        case .dropped:
            throw MCPError.internalError(notReady)
        }
    }
}

/// Read the actor's current routing state in one turn. Keep unknown or
/// contradictory bindings in scope and resolve fallback connections once.
enum MCPToolListNotifications {
    static func broadcast(on manager: isolated ServerNetworkManager, affectedWindowIDs: Set<Int>?) {
        var scope = MCPToolListBroadcastScope(affectedWindowIDs: affectedWindowIDs)
        if let affectedWindowIDs, !affectedWindowIDs.isEmpty {
            for (id, runID) in manager.runIDByConnectionID where manager.connections[id] != nil {
                scope.recordConnection(
                    runID: runID,
                    explicit: manager.presentationWindowByConnection[id],
                    resolved: manager.resolvedPresentationWindowByConnection[id]
                )
            }
        }

        manager.invalidateToolSchemaCache()
        for runID in Array(manager.runCatalogCausalWatermarkByRunID.keys) where affected(runID, on: manager, scope: scope) {
            manager.advanceRunCatalogCausalWatermark(for: runID)
        }
        for id in manager.connections.keys {
            if let runID = manager.runIDByConnectionID[id] {
                guard affected(runID, on: manager, scope: scope) else { continue }
            } else {
                guard scope.includesConnection(
                    explicit: manager.presentationWindowByConnection[id],
                    resolved: manager.resolvedPresentationWindowByConnection[id]
                ) else { continue }
            }
            guard let socket = manager.runCatalogSocketIncarnation(for: id) else { continue }
            manager.enqueueToolListChangedNotification(for: socket, force: false)
        }
    }

    private static func affected(
        _ runID: UUID,
        on manager: isolated ServerNetworkManager,
        scope: MCPToolListBroadcastScope
    ) -> Bool {
        scope.includesRun(
            runID, policy: manager.runPolicyStateByRunID[runID]?.windowID,
            routed: manager.presentationWindowByRun[runID],
            observed: manager.runCatalogObservationByRunID[runID]?.observerEndpoint?.windowID
        )
    }

    static func drain(_ socket: MCPRunCatalogSocketIncarnation, on manager: isolated ServerNetworkManager) async {
        while manager.toolListChangedDeliveries.beginSend(for: socket) {
            #if DEBUG
                if let beforeSend = manager.toolListDebugHooks.beforeToolListChangedSend {
                    await beforeSend(socket.connectionID)
                }
            #endif
            guard !Task.isCancelled else { return }
            guard manager.runCatalogSocketIsCurrent(socket), let connection = manager.connections[socket.connectionID] else {
                manager.toolListChangedDeliveries.remove(for: socket)
                return
            }
            await connection.notifyToolListChanged()
            guard !Task.isCancelled else { return }
            guard manager.runCatalogSocketIsCurrent(socket) else {
                manager.toolListChangedDeliveries.remove(for: socket)
                return
            }
            guard manager.toolListChangedDeliveries.finishSend(for: socket) else { return }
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
