import Foundation
import MCP
import RepoPromptDomainRuntime

extension AgentSessionRuntimeHost {
    /// Adopt a blocked writer in this workspace's existing runtime. Publication and the
    /// configured first save run against canonical state while any presenter catches up.
    func createManagedLane(
        workspaceID: UUID, creatorSessionID: UUID, sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        authorizesPublication: @escaping @MainActor () async -> Bool
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        guard let activation = workspaceActivation, let workspace = activation.workspaceLease?.snapshot,
              activation.retainedCarrierSessionID == nil, workspace.document.workspaceID == workspaceID,
              !workspace.document.metadata.isSystemWorkspace,
              !AppLaunchConfiguration.current.suppressesAgentSessionPersistence,
              let models = activation.modelAvailability
        else { throw AgentSessionLaneDestinationFailure.destinationChanged }

        func ownsDestination() -> Bool {
            activation.owns(scope: scope, route: route) && !scope.isRetiring && !Task.isCancelled
        }
        func matchesPlacement(_ candidate: DomainWorkspaceSnapshot) -> Bool {
            ownsDestination() && candidate.health.acceptsMutations && candidate.hasSamePlacement(as: workspace)
        }
        func admitsPublication() async -> Bool {
            guard ownsDestination(), await authorizesPublication(),
                  let current = await activation.authority.canonicalWorkspaceSnapshot(workspaceID) else { return false }
            return matchesPlacement(current)
        }
        guard await admitsPublication() else { throw AgentSessionLaneDestinationFailure.destinationChanged }
        let admission: DelegationSpawnAdmission.Admission?
        do {
            admission = try DelegationSpawnAdmission.admitOrThrow(creatorSessionID: creatorSessionID)
        } catch let MCPError.invalidParams(detail) {
            throw AgentSessionLaneSpawnAdmissionFailure(detail: detail ?? "The current delegation scope refused lane creation.")
        }
        defer { DelegationSpawnAdmission.finish(admission) }
        let allocation = AgentSessionCreationClaim(workspaceID: workspaceID)
        let lane: AgentHostSessionCreation
        do {
            lane = try await AgentHostSessionCreation.publish(
                on: self, allocation: allocation, kind: .oversightLane(creatorID: creatorSessionID),
                name: sessionName, connectionID: nil, validateSource: admitsPublication,
                sourceIsCurrent: ownsDestination, provesSource: matchesPlacement
            )
        } catch let failure as AgentHostSessionCreation.PublicationFailure {
            if let cause = AgentSessionLaneAdmissionFailure(result: failure.result) {
                throw AgentSessionLaneDestinationFailure.admissionRejected(cause)
            }
            throw AgentSessionLaneDestinationFailure.destinationChanged
        }
        let session = lane.command.writer.session
        let incomplete = AgentSessionLaneHostCreationOutcome.creationIncomplete(sessionID: allocation.sessionID, tabID: session.tabID)
        do {
            try DelegationSpawnAdmission.stageOnCanonicalCreation(admission, command: lane.command, creation: lane.creation)
            let configured = AgentModelCatalog.normalizeSelection(
                agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, availability: models, preserveUnavailableAgent: true
            )
            try await configureMCPModel(
                for: session, selection: configured, reasoningEffortRaw: selection.reasoningEffortRaw,
                parameters: selection.modelParameterSelections, requireAdmission: {
                    try lane.requireProvisionalPlacement()
                    guard ownsDestination() else { throw AgentSessionLaneDestinationFailure.destinationChanged }
                }
            )
            guard AgentSessionLanePolicy.matches(selection, session: session), await admitsPublication() else {
                throw AgentSessionLaneDestinationFailure.destinationChanged
            }
            let command = try await lane.commitConfiguredCreation()
            guard command.isCurrent, ownsDestination() else { return incomplete }
            return .created(sessionID: allocation.sessionID, tabID: session.tabID, bindingToken: command.writer.restoration)
        } catch {
            lane.retainIncompleteLane(message: "This lane did not finish its initial configuration. Create a new lane.")
            return incomplete
        }
    }
}
