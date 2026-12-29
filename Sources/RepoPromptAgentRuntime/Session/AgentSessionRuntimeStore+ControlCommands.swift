import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package extension AgentSessionRuntimeStore.Scope {
    enum MCPControlReadResolution {
        case available(AgentTabSession)
        case unavailable
        case expired

        package var session: AgentTabSession? {
            if case let .available(session) = self { return session }
            return nil
        }
    }

    struct RemoteSessionControlCheck: Equatable {
        package let activeAgentSessionID: UUID?
        package let selectedAgent: AgentProviderKind
        package let permitsBoundOperationAndSave: Bool
    }

    // MARK: - Exact Session Queries

    func containsExactSession(_ session: AgentTabSession) -> Bool {
        sessions[session.tabID] === session
    }

    // MARK: - MCP Control Queries & Commands

    /// Only selects an exact receipt for teardown. This deliberately does not grant a
    /// writer: an abandoned context must remain removable after its claim was superseded.
    func mcpControlSessionForTeardown(sessionID: UUID) -> AgentTabSession? {
        let matches = sessions.values.filter { $0.mcpControlContext?.sessionID == sessionID }
        return matches.count == 1 ? matches.first : nil
    }

    /// Control provenance and live writer uniqueness are independent fences. Even an
    /// unbound copied context preserves the existing local ambiguity veto.
    func mcpControlledWriter(sessionID: UUID) -> AgentSessionRuntimeStore.Writer? {
        guard let session = mcpControlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.writerIdentity.sessionID == sessionID,
              context.registration.sessionID == sessionID else { return nil }
        return originatingWriter(identity: context.writerIdentity, session: session)
    }

    /// Select only the context installed on this exact claim, not an unbound copy or a
    /// replacement incarnation. Conflicting write claims do not expire an existing read receipt.
    func mcpControlRead(
        sessionID: UUID,
        registration: DomainAgentSessionRegistration? = nil
    ) -> MCPControlReadResolution {
        let matches = sessions.values.filter { session in
            guard let context = session.mcpControlContext,
                  context.sessionID == sessionID,
                  context.writerIdentity.sessionID == sessionID,
                  context.registration.sessionID == sessionID,
                  registration == nil || context.registration == registration else { return false }
            return matchesControlReadIdentity(context.writerIdentity, session: session)
        }
        guard matches.count <= 1 else { return .unavailable }
        return matches.first.map(MCPControlReadResolution.available) ?? .expired
    }

    func mcpRegistration(sessionID: UUID) -> DomainAgentSessionRegistration? {
        mcpControlRead(sessionID: sessionID).session?.mcpControlContext?.registration
    }

    func mcpWaitCursor(sessionID: UUID) -> DomainAgentSessionWaitCursor? {
        guard let context = mcpControlRead(sessionID: sessionID).session?.mcpControlContext else { return nil }
        return DomainAgentSessionWaitCursor(registration: context.registration, epoch: context.currentEpoch)
    }

    func mcpControlContextMatches(
        tabID: UUID,
        sessionID: UUID,
        activationID: UUID,
        registration: DomainAgentSessionRegistration
    ) -> Bool {
        guard let writer = mcpControlledWriter(sessionID: sessionID),
              writer.isCurrent,
              writer.session.tabID == tabID,
              let context = writer.session.mcpControlContext
        else {
            return false
        }
        return context.sessionID == sessionID
            && context.activationID == activationID
            && context.registration == registration
            && writer.identity.sessionID == sessionID
    }

    func matchesObservedMCPControl(
        session: AgentTabSession,
        binding: AgentSessionRestorationBindingToken?,
        sessionID: UUID,
        context: AgentMCPControlContext
    ) -> Bool {
        containsExactSession(session)
            && session.currentRestorationBindingToken == binding
            && mcpControlContextMatches(
                tabID: session.tabID,
                sessionID: sessionID,
                activationID: context.activationID,
                registration: context.registration
            )
    }

    /// Updates `mcpFollowUpRunPending` for the exact controlled writer. Enabling pending
    /// requires command admission; returns the mutated session when state actually changed.
    @discardableResult
    func setMCPFollowUpRunPending(sessionID: UUID, _ pending: Bool) -> AgentTabSession? {
        guard let writer = mcpControlledWriter(sessionID: sessionID),
              writer.session.mcpFollowUpRunPending != pending else { return nil }
        if pending {
            guard case .success = writer.admitCommand() else { return nil }
        }
        writer.session.mcpFollowUpRunPending = pending
        return writer.session
    }

    /// Applies committed terminal publication metadata only to the exact surviving session
    /// incarnation and control activation, never to a rebound or replaced object.
    @discardableResult
    func applyMCPTerminalPublicationResult(
        session: AgentTabSession,
        binding: AgentSessionRestorationBindingToken?,
        expectedContext: AgentMCPControlContext,
        publishedEpoch: AgentRunTurnEpoch,
        result: AgentRunTerminalPublicationResult
    ) -> Bool {
        // Scope and object identity alone survive a remove/reinstall of the same
        // session. A late result still belongs to the original claim and turn.
        guard matchesControlReadIdentity(expectedContext.writerIdentity, session: session),
              session.currentRestorationBindingToken == binding,
              var liveContext = session.mcpControlContext,
              liveContext.writerIdentity == expectedContext.writerIdentity,
              liveContext.activationID == expectedContext.activationID,
              liveContext.registration == expectedContext.registration,
              expectedContext.currentEpoch == publishedEpoch,
              liveContext.currentEpoch == publishedEpoch
        else { return false }
        if let successorEpoch = result.successorEpoch {
            liveContext.currentEpoch = successorEpoch
            liveContext.preparedEpoch = successorEpoch
            session.mcpControlContext = liveContext
        }
        if result.isResolved, session.mcpControlCleanupTask == nil {
            session.mcpControlCleanupTask = Task {}
        }
        return true
    }

    /// Synchronously detaches the runtime-owned MCP control state for an exact session
    /// incarnation while enforcing structural ownership and local ambiguity vetoes.
    /// Returns the incremented activation generation when detach succeeds.
    func detachMCPControlState(
        session: AgentTabSession,
        expectedContext: AgentMCPControlContext,
        requireInactive: Bool,
        publishChanges: Bool,
        beforeDetach: (AgentTabSession) -> Void = { _ in },
        restorePermissionProfile: (AgentTabSession) -> Void
    ) -> UInt64? {
        let activation = session.mcpControlActivationGeneration
        let installation = membership(of: session)?.identity
        func mayDetach() -> Bool {
            // Teardown can outlive its writer. Preserve the local ambiguity veto
            // and the structural installation holder even under conflicting claims.
            containsExactSession(session)
                && session.mcpControlActivationGeneration == activation
                && membership(of: session)?.identity == installation
                && session.mcpControlContext == expectedContext
                && (!requireInactive || !session.runState.isActive)
                && sessions.values.count(where: { $0.mcpControlContext?.sessionID == expectedContext.sessionID }) == 1
                && !hasOtherControlResourceHolder(expectedContext, excluding: session)
        }
        guard mayDetach() else { return nil }
        beforeDetach(session)
        // Withdrawing queued Codex input may synchronously notify other owners.
        guard mayDetach() else { return nil }
        session.mcpControlActivationGeneration &+= 1
        let generation = session.mcpControlActivationGeneration
        session.mcpStateObservationCancellable?.cancel()
        session.mcpStateObservationCancellable = nil
        session.mcpControlCleanupTask?.cancel()
        session.mcpControlCleanupTask = nil
        session.mcpFollowUpRunPending = false
        if expectedContext.forceAutoEditEnabled {
            session.autoEditEnabled = expectedContext.autoEditEnabledBeforeOverride
        }
        session.mcpControlContext = nil
        // The app's setter synchronously applies provider permissions. It must see
        // detached control and restored auto-edit before presentation is notified.
        restorePermissionProfile(session)
        if publishChanges, containsExactSession(session), membership(of: session)?.identity == installation,
           session.mcpControlActivationGeneration == generation, session.mcpControlContext == nil
        {
            presentation.mcpControlChanged(session, controlled: false)
            presentation.permissionsChanged(session)
        }
        return generation
    }

    func isMCPControlDetached(session: AgentTabSession, generation: UInt64) -> Bool {
        containsExactSession(session)
            && session.mcpControlActivationGeneration == generation
            && session.mcpControlContext == nil
            && !session.runState.isActive
    }

    // MARK: - Remote Session Control Queries

    func remoteSessionControlCheck(tabID: UUID) -> RemoteSessionControlCheck? {
        guard let session = sessions[tabID] else { return nil }
        return RemoteSessionControlCheck(
            activeAgentSessionID: session.activeAgentSessionID,
            selectedAgent: session.selectedAgent,
            permitsBoundOperationAndSave: session.permitsBoundOperationAndSave
        )
    }

    func hasActiveRun(for provider: AgentProviderKind) -> Bool {
        sessions.values.contains { $0.selectedAgent == provider && $0.runState.isActive }
    }

    // MARK: - Oversight Control Commands

    func clearOversightWakeSuppression(tabID: UUID) {
        sessions[tabID]?.oversight.clearWakeSuppression()
    }

    func reconcileOversightOverseerMessageSuppression(
        tabID: UUID,
        pending: [AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity]
    ) {
        sessions[tabID]?.oversight.reconcileOverseerMessageSuppression(pending: pending)
    }

    func periodicIdleWakeRequiresOversight(tabID: UUID) -> Bool {
        sessions[tabID]?.oversight.periodicIdleWakeRequiresOversight == true
    }
}
