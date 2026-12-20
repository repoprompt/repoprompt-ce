import Darwin
import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer

extension ServerNetworkManager {
    /// Evidence for a single controller handoff. This holds no route, grant or host alive.
    struct DeferredTransport {
        struct Binding: Equatable {
            let writer: AgentSessionRuntimeStore.WriterIdentity
            let carrier: UUID?
            let worktrees: AgentSessionWorktreeBindingState

            init?(_ snapshot: MCPTabContextSnapshot?) {
                guard let snapshot, case let .captured(writer) = snapshot.modelWriterAtBinding else { return nil }
                self.writer = writer
                carrier = snapshot.savedCarrierSessionID
                worktrees = snapshot.worktreeBindingState
            }
        }

        let binding: Binding
        let policyID: UUID
        let route: AgentSessionLinkRunCatalogRouteToken
        let socket: MCPRunCatalogSocketIncarnation
        let peer: MCPApprovalProcessIdentity
        let provider: MCPApprovalProcessIdentity
        let origin: UUID
        let role: AgentModelCatalog.TaskLabelKind?
        let allowsControl: Bool
    }

    func joinDeferredCleanup(_ receipt: MCPRunRoutingCleanupReceipt) async {
        guard receipt.managerIdentity == ObjectIdentifier(self), deferredCleanupWaiters[receipt.policyID] != nil else { return }
        #if DEBUG
            await receipt.routeOwner?.test_onDeferredCleanupJoin?()
        #endif
        guard deferredCleanupWaiters[receipt.policyID] != nil else { return }
        await withCheckedContinuation { deferredCleanupWaiters[receipt.policyID]?.append($0) }
    }

    func discardDeferredTransport(_ receipt: MCPRunRoutingCleanupReceipt) {
        guard receipt.managerIdentity == ObjectIdentifier(self) else { return }
        // Cancellation may arrive while capture is suspended on the route owner.
        receipt.markConsumed()
        if deferredTransports[receipt.runID]?.policyID == receipt.policyID {
            deferredTransports.removeValue(forKey: receipt.runID)
        }
    }

    func captureDeferredTransport(_ receipt: MCPRunRoutingCleanupReceipt) async -> DeferredTransport? {
        guard ownsRunRegistration(receipt),
              let client = AgentProviderKind.antigravity.mcpClientNameHint,
              runPolicyStateByRunID[receipt.runID]?.expectedAgentPIDsByClient[Self.clientStorageKey(client)] != nil,
              let route = await authoritativeRunCatalogRouteToken(for: receipt.runID),
              let owner = receipt.routeOwner,
              let binding = await MainActor.run(body: { () -> DeferredTransport.Binding? in
                  let endpoint = route.observerEndpoint
                  guard owner.registeredModelObserverEndpoint(
                      registration: receipt, connectionID: route.connectionID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID
                  ) == endpoint else { return nil }
                  return DeferredTransport.Binding(owner.runRouteBindings.tabContextByConnectionID[route.connectionID])
              }) else { return nil }
        #if DEBUG
            await owner.test_beforeDeferredTransportPublication?(receipt)
        #endif
        guard isCurrentCatalogRouteToken(route), ownsRunRegistration(receipt), route.routingAuthorityGeneration == receipt.routingAuthorityGeneration,
              let state = runPolicyStateByRunID[receipt.runID], state.purpose == .agentModeRun,
              let pids = state.expectedAgentPIDsByClient[Self.clientStorageKey(client)], pids.count == 1,
              let pid = pids.first, let provider = MCPApprovalProcessIdentity.read(pid: pid),
              let socket = runCatalogSocketIncarnation(for: route.connectionID),
              let peer = identityContextByConnection[route.connectionID]?.verifiedAgentHelper,
              runCleanupOwnershipByConnectionID[route.connectionID]?.policyID == receipt.policyID
        else { return nil }
        let transport = DeferredTransport(
            binding: binding, policyID: receipt.policyID, route: route, socket: socket, peer: peer, provider: provider,
            origin: state.expectedAgentPIDOriginsByClient[Self.clientStorageKey(client)]?[pid] ?? receipt.policyID,
            role: state.taskLabelKind, allowsControl: state.allowsAgentExternalControlTools
        )
        return transportIsCurrent(transport, client: client) ? transport : nil
    }

    func deferredRegistrationIsCurrent(_ policy: ClientConnectionPolicy, client: String) -> Bool {
        guard let transport = policy.deferredTransport else { return true }
        let key = Self.clientStorageKey(client)
        let pid = transport.provider.pid
        guard let registration = policy.cleanupReceipt, ownsRunRegistration(registration),
              let state = runPolicyStateByRunID[registration.runID],
              state.expectedAgentPIDsByClient[key] == [pid], state.expectedAgentPIDOriginsByClient[key]?[pid] == transport.origin
        else { return false }
        return transportIsCurrent(transport, client: client)
    }

    func transportIsCurrent(_ transport: DeferredTransport, client: String) -> Bool {
        let id = transport.socket.connectionID
        return !Task.isCancelled && runCatalogSocketIsCurrent(transport.socket)
            && connectionLifecycleState.isLive(connectionID: id, generation: transport.route.connectionLifecycleGeneration)
            && MCPClientIdentity.sameFamily(client, AgentProviderKind.antigravity.mcpClientNameHint)
            && MCPClientIdentity.sameFamily(identityContextByConnection[id]?.clientName, client)
            && identityContextByConnection[id]?.verifiedAgentHelper == transport.peer
            && bootstrapObservedPeerPIDByConnectionID[id] == Int(transport.peer.pid)
            && MCPApprovalProcessIdentity.read(pid: transport.peer.pid) == transport.peer
            && MCPApprovalProcessIdentity.read(pid: transport.provider.pid) == transport.provider
            && isAncestor(expectedPIDs: [transport.provider.pid], ofPid: transport.peer.pid)
    }
}
