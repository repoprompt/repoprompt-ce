import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptMCPServer

/// Completed deferred turns normally consume their policy and remove their mapping. Neither
/// absence is failure evidence. Only Antigravity currently retains a verified session-bound
/// transport for adoption by the next lease. Pre-prompt providers instead fail startup when
/// releaseWhenRouted fails; an armed policy alone cannot prove a lost connection.
enum ACPDeferredRouteRecovery {
    struct Evidence {
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let policyID: UUID
        let providerPID: Int32
        let route: AgentSessionLinkRunCatalogRouteToken

        func matches(_ process: MCPRunRoutingProcessRegistration, writer: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID) -> Bool {
            let receipt = process.receipt
            let endpoint = route.observerEndpoint
            return self.writer == writer && endpoint.workspaceID == writer.workspaceID
                && endpoint.sessionID == writer.sessionID && endpoint.tabID == tabID
                && endpoint.persistentBindingGeneration == writer.restoration.bindingIdentity.generation
                && endpoint.bindingTransitionGeneration == writer.restoration.bindingTransitionGeneration
                && endpoint.windowID == receipt.routeID && route.runID == receipt.runID
                && route.routingAuthorityGeneration == receipt.routingAuthorityGeneration
                && policyID == receipt.policyID && providerPID == process.pid && receipt.isConsumed
        }
    }

    struct Probe {
        let droppedRunID: UUID?
        let retirement: AgentIdleRetirement.Claim?
    }

    /// The dropped route cannot serve this turn, and its busy process cannot be replaced for it.
    static func busyRefusal(for agent: AgentProviderKind) -> String {
        "\(agent.displayName) lost its connection to RepoPrompt's tools and still has work in progress, so it wasn't restarted. Your message wasn't sent. Try again when that work finishes."
    }

    static func droppedTransport(runID: UUID) async -> Evidence? {
        await droppedTransport(runID: runID, network: .shared)
    }

    /// Read the single retained transport and the physical connection fence together. A live
    /// connection with a stale catalog, a server restart, or a successor policy is not a drop.
    static func droppedTransport(runID: UUID, network: isolated ServerNetworkManager) -> Evidence? {
        guard let transport = network.deferredTransports[runID],
              network.deferredCleanupWaiters[transport.policyID] == nil,
              network.runPolicyStateByRunID[runID] == nil,
              network.pendingPolicyApplicationIDByRunID[runID] == nil,
              network.isRunningState, network.isEnabledState,
              network.lifecycleGeneration == transport.route.connectionLifecycleGeneration,
              !network.hasLiveProviderInputConnection(transport.route),
              MCPApprovalProcessIdentity.read(pid: transport.provider.pid) == transport.provider else { return nil }
        return Evidence(writer: transport.binding.writer, policyID: transport.policyID, providerPID: transport.provider.pid, route: transport.route)
    }

    /// A dropped, previously admitted transport cannot be adopted by the next lease.
    /// Probe before the existing reusability fence, even when no evidence is found.
    @MainActor
    static func probeDroppedRoute(
        controller: ACPAgentSessionController,
        isCompatible: Bool,
        dedicatedNoteID: AgentSelfCompactionDispatchID?,
        runRequest: ACPRunRequest,
        session: AgentTabSession,
        origin: AgentSessionRuntimeStore.Command,
        tabID: UUID,
        droppedTransport: (UUID) async -> Evidence?
    ) async -> Probe {
        var droppedRunID: UUID?
        if isCompatible, dedicatedNoteID == nil, runRequest.agentKind == .antigravity,
           let runID = session.runID, let resumeID = runRequest.resumeSessionID, !resumeID.isEmpty,
           let evidence = await droppedTransport(runID),
           let process = await controller.routingProcessRegistration(includeCompletedTurn: true),
           process.receipt.runID == runID, let route = origin.writer.scope.executableHost?.route,
           process.receipt.routeOwner === route, evidence.matches(process, writer: origin.identity, tabID: tabID)
        {
            droppedRunID = runID
        }
        guard let droppedRunID, await !controller.isRetired else { return Probe(droppedRunID: nil, retirement: nil) }
        let retirement = await controller.claimIdleRetirement()
        return Probe(droppedRunID: droppedRunID, retirement: retirement)
    }

    /// Recheck the exact process after all probes. This turn has not sent anything;
    /// callers fall through to ordinary replacement with the original resume request once.
    /// Only a retired process can skip this commit. A prompt that is still settling also
    /// makes a controller non-reusable, but it must retain its process and route.
    @MainActor
    static func commitDroppedRouteReplacement(
        runID: UUID,
        session: AgentTabSession,
        runRequest: ACPRunRequest,
        origin: AgentSessionRuntimeStore.Command,
        antigravityHostIsDrained: (UUID) -> Bool,
        retirement: AgentIdleRetirement.Claim?
    ) -> Bool {
        guard session.runID == runID, session.providerSessionID == runRequest.resumeSessionID,
              let route = origin.writer.scope.executableHost?.route, !route.isClosing,
              route.runRouteBindings.connectionID(forRunID: runID) == nil,
              session.pendingACPSteeringInstructions.isEmpty, session.acpSteeringFlushTask == nil,
              antigravityHostIsDrained(runID), retirement?.commit() == true
        else { return false }
        return true
    }
}
