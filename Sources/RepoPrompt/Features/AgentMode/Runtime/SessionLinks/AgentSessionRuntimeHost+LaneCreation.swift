import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentSessionRuntimeHost {
    /// Adopt a blocked writer in this workspace's existing runtime. Publication and the
    /// configured first save run against canonical state while any presenter catches up.
    func createManagedLane(
        workspaceID: UUID, creatorSessionID: UUID, sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition? = nil,
        authorizesPublication: @escaping @MainActor () async -> Bool
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        guard let activation = workspaceActivation, let workspace = activation.workspaceLease?.snapshot,
              activation.retainedCarrierSessionID == nil, workspace.document.workspaceID == workspaceID,
              !AppLaunchConfiguration.current.suppressesAgentSessionPersistence,
              let models = activation.modelAvailability
        else { throw AgentSessionLaneDestinationFailure.destinationChanged }

        func workflowAvailability() -> AgentWorkflowAvailability {
            AgentWorkflowAvailability.current(workflow, routeToolSupport: effectiveWorkflowRouteToolSupport)
        }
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
        if case let .unavailable(reason) = workflowAvailability() { throw reason }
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
                sourceIsCurrent: { ownsDestination() && workflowAvailability() == .available }, provesSource: matchesPlacement
            )
        } catch let failure as AgentHostSessionCreation.PublicationFailure {
            if let cause = AgentSessionLaneAdmissionFailure(result: failure.result) {
                if !cause.workingCommitted, cause.retainedAdmission == nil, case let .unavailable(reason) = workflowAvailability() { throw reason }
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

extension AgentSessionLaneAdmissionFailure {
    @MainActor
    init?(result: WorkspaceAgentFreshAdmission.Result) {
        let receipt: AgentAdmissionPersistenceReceipt
        let reason: AgentSessionLifecycleAuthority.RejectionReason
        let retained: RetainedAdmission?
        switch result {
        case .created: return nil
        case let .rejected(failed, rejection):
            (receipt, reason, retained) = (failed, rejection, nil)
        case let .recoveryRequired(identity, failed, rejection, recovery):
            receipt = failed
            reason = rejection
            let disposition: RetainedAdmission.Recovery = switch recovery {
            case .recovered: .recovered
            case .alreadyRecovered: .alreadyRecovered
            case .localOnly: .localOnly
            case .ownershipChanged: .ownershipChanged
            case .retryablePartial: .retryablePartial
            case let .failed(category): .failed(category.rawValue)
            case let .blockedManual(category): .blockedManual(category.rawValue)
            }
            retained = .init(identity: identity, recovery: disposition)
        }
        self.init(
            reason: reason.rawValue, saveResult: receipt.outcome.diagnosticCategory,
            category: receipt.outcome.normalizedFailureCategory?.rawValue ?? "none",
            domainDiagnostic: receipt.outcome.domainDiagnostic, domainErrorCode: receipt.outcome.domainErrorCode?.rawValue,
            workingCommitted: receipt.outcome.workingCommitted || receipt.commitEvidence != .none, retainedAdmission: retained
        )
    }
}
