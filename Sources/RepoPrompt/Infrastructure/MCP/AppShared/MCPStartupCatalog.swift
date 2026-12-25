import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer

/// The UI-owned portion of a catalog sample. Never includes grants from the link authority.
struct MCPCatalogRoleInputs {
    let bootstrapState: AgentSessionOverseerBootstrapState?
    let transientRefusal: Bool
    let oversightEnabled: Bool
    let globalOverseer: Bool
    let holdsLiveScope: Bool
    let canConfigureOwnWake: Bool

    @MainActor
    init(endpoint: DomainAgentSessionLinkEndpointIdentity, runID: UUID) {
        let bridge = AgentSessionLinkRuntimeBridge.shared
        bootstrapState = bridge.overseerBootstrapState(for: endpoint)
        transientRefusal = bridge.overseerBootstrapRefusal(for: endpoint)?.isPermanent == false
        oversightEnabled = ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.agentSessionLink)
        globalOverseer = OverseerAuthorizationEngine.current.listsFullOversightSurface
        holdsLiveScope = bridge.delegationScopes.hasLiveScopeForCatalog(grantedTo: endpoint.sessionID)
        canConfigureOwnWake = WindowStatesManager.canListSelfConfigureWake(for: endpoint, runID: runID)
    }
}

/// One revocable publication from the original host's final policy check. Only the first
/// tools/list and its handshake warmup can use it. Never used for execution or route admission.
final class MCPStartupCatalog: @unchecked Sendable {
    let id = UUID()
    let socket: MCPRunCatalogSocketIncarnation
    let policyID: UUID
    let admissionRevision: UUID
    let binding: ServerNetworkManager.DeferredTransport.Binding
    let attemptID: UUID?
    let ownerID: ObjectIdentifier
    let route: AgentSessionLinkRunCatalogRouteToken
    let advertisementRevision: UInt64
    let disabled: Set<String>
    let scopeExpiry: Date?
    let roles: MCPCatalogRoleInputs
    let support: MCPRouteToolSupport
    let handle: MCPDomainToolRegistrationHandle
    let generation: UInt64
    let runtime: MCPDomainRuntime

    @MainActor
    init?(
        socket: MCPRunCatalogSocketIncarnation, receipt: MCPRunRoutingCleanupReceipt,
        admissionRevision: UUID, context: MCPTabContextSnapshot,
        endpoint: DomainAgentSessionLinkEndpointIdentity, support: MCPRouteToolSupport,
        handle: MCPDomainToolRegistrationHandle, generation: UInt64,
        runtime: MCPDomainRuntime
    ) {
        guard let binding = ServerNetworkManager.DeferredTransport.Binding(context), let ownerID = context.routeOwnerIdentity else { return nil }
        self.binding = binding
        self.ownerID = ownerID
        attemptID = context.runAttemptIDAtBinding
        self.admissionRevision = admissionRevision
        self.socket = socket
        policyID = receipt.policyID
        route = .init(
            runID: receipt.runID, observerEndpoint: endpoint, connectionID: socket.connectionID,
            routingAuthorityGeneration: receipt.routingAuthorityGeneration, connectionLifecycleGeneration: socket.lifecycleGeneration
        )
        self.support = support
        self.handle = handle
        self.generation = generation
        self.runtime = runtime
        advertisementRevision = ServerNetworkManager.catalogAdvertisementRevision
        disabled = ToolAvailabilityStore.sharedEffectiveDisabledToolsSnapshot()
        scopeExpiry = ServerNetworkManager.runCatalogScopeOfferExpiry(grantedTo: endpoint.sessionID)
        roles = MCPCatalogRoleInputs(endpoint: endpoint, runID: receipt.runID)
    }

    @MainActor
    func matches(_ bindings: MCPRunRouteBindings, connectionID: UUID) -> Bool {
        let endpoint = route.observerEndpoint
        guard bindings.hasCurrentMapping(runID: route.runID, connectionID: connectionID, expectedTabID: endpoint.tabID),
              bindings.cleanupOwnership(for: connectionID)?.policyID == policyID,
              let tab = bindings.tabContextByConnectionID[connectionID] else { return false }
        return tab.routeOwnerIdentity == ownerID && tab.windowID == endpoint.windowID && tab.workspaceID == endpoint.workspaceID
            && tab.activeAgentSessionID == endpoint.sessionID && tab.runAttemptIDAtBinding == attemptID
            && ServerNetworkManager.DeferredTransport.Binding(tab) == binding
    }

    func hasActiveCatalog() async -> Bool {
        guard let descriptor = await runtime.routingCoordinator.windowDescriptor(windowID: route.observerEndpoint.windowID),
              descriptor.generation == generation, !descriptor.isClosing else { return false }
        return await runtime.toolRegistry.isActive(handle)
    }

    static func current(
        for socket: MCPRunCatalogSocketIncarnation,
        in network: isolated ServerNetworkManager
    ) -> MCPStartupCatalog? {
        let connectionID = socket.connectionID
        guard let current = network.cachedModelRunRoute(connectionID: connectionID),
              network.runCatalogListSuccessByConnectionID[connectionID] != .init(socket: socket, runID: current.runID),
              let state = network.runPolicyStateByRunID[current.runID],
              let receipt = state.cleanupReceipt, let owner = receipt.routeOwner,
              let sample = owner.runRouteBindings.startupCatalogs.withLock({ $0[connectionID] }),
              network.runCleanupOwnershipByConnectionID[connectionID]?.policyID == sample.policyID,
              sample.admissionRevision == state.admissionRevision,
              sample.socket == socket, sample.policyID == receipt.policyID, sample.route.runID == current.runID,
              sample.route.observerEndpoint.workspaceID == current.workspaceID,
              sample.advertisementRevision == ServerNetworkManager.catalogAdvertisementRevision,
              sample.scopeExpiry.map({ Date() < $0 }) ?? true,
              sample.handle.registryID == network.domainHost.registry.registryID,
              network.domainHost.registry === sample.runtime.toolRegistry,
              network.ownsRunRegistration(receipt), network.runCatalogSocketIsCurrent(socket),
              network.isCurrentCatalogRouteToken(sample.route)
        else { return nil }
        return sample
    }

    func resolvedRouteToolSupport(
        forConnection connectionID: UUID,
        windowID effectiveWindowID: Int,
        in network: isolated ServerNetworkManager
    ) async -> MCPRouteToolSupport {
        guard route.connectionID == connectionID,
              route.observerEndpoint.windowID == effectiveWindowID,
              await hasActiveCatalog(),
              Self.current(for: socket, in: network) === self
        else { return .none }
        return support
    }

    /// A relist can record late evidence and request repair. The first response must
    /// already be current, since a client may never relist. Reject before staging
    /// any publication so the existing admission-bounded retry reshapes the result.
    static func firstListIsCurrent(
        catalogIsCurrent: Bool,
        membershipAgrees: Bool,
        returnedSurface: Data?,
        computedSurface: Data?,
        offerInputs: MCPRunCatalogOfferInputs?,
        currentOfferInputs: MCPRunCatalogOfferInputs?
    ) -> Bool {
        guard catalogIsCurrent, membershipAgrees, returnedSurface == computedSurface,
              let offerInputs, let currentOfferInputs,
              offerInputs.outboundRevision == currentOfferInputs.outboundRevision,
              offerInputs.inboundRevision == currentOfferInputs.inboundRevision
        else { return false }
        return true
    }
}

extension MCPHostRouteResources {
    func publishStartupCatalog(
        receipt: MCPRunRoutingCleanupReceipt,
        socket: MCPRunCatalogSocketIncarnation,
        admissionRevision: UUID
    ) {
        guard identity.kind == .independent, receipt.providerContextResolver != nil,
              let handle = catalogHandle, let support = catalogRouteToolSupport,
              let descriptor, !descriptor.isClosing,
              let context = runRouteBindings.tabContextByConnectionID[socket.connectionID], let workspaceID = context.workspaceID,
              let endpoint = registeredModelObserverEndpoint(
                  registration: receipt, connectionID: socket.connectionID, workspaceID: workspaceID, tabID: context.tabID
              ),
              let sample = MCPStartupCatalog(
                  socket: socket, receipt: receipt, admissionRevision: admissionRevision, context: context,
                  endpoint: endpoint, support: support, handle: handle, generation: descriptor.generation,
                  runtime: domainRuntime
              )
        else { return }
        AgentSessionRuntimeStore.shared.observeStartupWriter(sessionID: endpoint.sessionID) { [weak runRouteBindings, weak sample] in
            guard let sample else { return }
            runRouteBindings?.withdraw(sample)
        }
        runRouteBindings.startupCatalogs.withLock { $0[socket.connectionID] = sample }
    }
}
