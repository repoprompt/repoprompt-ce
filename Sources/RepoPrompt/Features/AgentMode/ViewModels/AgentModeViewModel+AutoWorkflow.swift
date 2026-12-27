import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    /// Submission-local advice. Never installed as the user's manual picker selection.
    struct AutoWorkflowTurnSelection {
        let workflow: AgentWorkflowDefinition
        let sessionIdentity: ObjectIdentifier
        let workflowMutationGeneration: UInt64
        let configuration: AutoWorkflowConfiguration
        let catalog: [AgentWorkflowDefinition]
    }

    func autoWorkflowIsEligible(session: TabSession, text: String, scope: AgentSessionRuntimeStore.Scope? = nil) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.hasPrefix("/") && autoWorkflowSessionIsInitial(session, scope: scope)
    }

    private func autoWorkflowSessionIsInitial(_ session: TabSession, scope: AgentSessionRuntimeStore.Scope? = nil) -> Bool {
        let ownerSessions = (scope ?? runtimeSessionStore).sessions
        guard ownerSessions[session.tabID] === session,
              session.localConversationOrigin != nil,
              session.hasLoadedPersistedState,
              session.providerSessionID == nil,
              session.codexConversationID == nil,
              session.mcpControlContext == nil,
              !session.isMCPOriginated,
              session.parentSessionID == nil,
              !session.pendingHandoff.hasPayload,
              !session.runState.isActive,
              !session.hasSentFirstMessage,
              session.runID == nil,
              session.activeRunAttemptID == nil,
              session.items.isEmpty,
              session.transcript.turns.isEmpty
        else { return false }
        return true
    }

    func autoWorkflowCatalog(for session: TabSession? = nil, scope: AgentSessionRuntimeStore.Scope? = nil) -> [AgentWorkflowDefinition] {
        #if DEBUG
            if let catalog = test_autoWorkflowCatalog { return catalog }
        #endif
        return workflowStore.automaticSelectionCatalog {
            effectiveWorkflowAvailability(for: $0, session: session, scope: scope) == .available
        }
    }

    /// Manual choices (including edits made while a judgment was pending) always win.
    func effectiveWorkflow(session: TabSession, autoWorkflow: AutoWorkflowTurnSelection?, scope: AgentSessionRuntimeStore.Scope? = nil) -> AgentWorkflowDefinition? {
        if let manual = session.selectedWorkflow { return manual }
        guard let selection = autoWorkflow,
              selection.sessionIdentity == ObjectIdentifier(session),
              selection.workflowMutationGeneration == session.userWorkflowSelectionMutationGeneration,
              selection.configuration == modelRouterSettingsStore.autoWorkflowConfiguration(),
              selection.configuration.enabled,
              selection.catalog == autoWorkflowCatalog(for: session, scope: scope),
              autoWorkflowSessionIsInitial(session, scope: scope)
        else { return nil }
        return selection.workflow
    }

    func chooseAutoWorkflow(
        text: String,
        claim: AgentComposerSubmitClaim,
        session: TabSession
    ) async -> AutoWorkflowTurnSelection? {
        let configuration = modelRouterSettingsStore.autoWorkflowConfiguration()
        let generation = session.userWorkflowSelectionMutationGeneration
        guard !Task.isCancelled, configuration.enabled, session.selectedWorkflow == nil,
              autoWorkflowSessionIsInitial(session, scope: claim.scope) else { return nil }
        await workflowStore.waitForRefresh()
        guard !Task.isCancelled, configuration == modelRouterSettingsStore.autoWorkflowConfiguration(),
              generation == session.userWorkflowSelectionMutationGeneration, claim.ownsInput(to: session),
              session.selectedWorkflow == nil,
              autoWorkflowIsEligible(session: session, text: text, scope: claim.scope),
              let excerpt = AutoEffortTaskSummary.make(from: AgentTaskRoutingTaskExcerpt.make(from: text)),
              let runtime = modelRouterRuntime,
              let backendID = configuration.selectedBackendID,
              runtime.isBackendReady(backendID)
        else { return nil }
        let catalog = autoWorkflowCatalog(for: session, scope: claim.scope)
        guard !catalog.isEmpty else { return nil }
        claim.cancellation.retainProducer()
        defer { claim.cancellation.releaseProducer() }
        guard let registration = await runtime.registry.registration(for: backendID),
              !Task.isCancelled, claim.ownsInput(to: session),
              session.selectedWorkflow == nil,
              session.userWorkflowSelectionMutationGeneration == generation,
              configuration == modelRouterSettingsStore.autoWorkflowConfiguration(),
              let prepared = try? AutoWorkflowDecisionPolicy().build(
                  requestID: UUID(), maskedTaskExcerpt: excerpt, workflows: catalog,
                  capabilities: registration.capabilities
              )
        else { return nil }
        // Own a cancellable task before suspending. A fresh UUID keeps this reservation
        // independent from Model Router and its reprompt speculation/retry IDs.
        let task = Task {
            await runtime.coordinator.decide(
                serviceID: backendID, request: prepared.request, consumerRevision: configuration.revision
            )
        }
        autoWorkflowJudgments[claim.attempt.id] = task
        ui.composer.pendingSubmissions[claim.attempt.id]?.isChoosingWorkflow = true
        defer {
            autoWorkflowJudgments[claim.attempt.id] = nil
            ui.composer.pendingSubmissions[claim.attempt.id]?.isChoosingWorkflow = false
        }
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled,
              claim.ownsInput(to: session),
              autoWorkflowIsEligible(session: session, text: text, scope: claim.scope),
              case let .workflow(workflow)? = prepared.selection(for: outcome)
        else { return nil }
        let selection = AutoWorkflowTurnSelection(
            workflow: workflow, sessionIdentity: ObjectIdentifier(session),
            workflowMutationGeneration: generation, configuration: configuration, catalog: catalog
        )
        return effectiveWorkflow(session: session, autoWorkflow: selection, scope: claim.scope) == workflow ? selection : nil
    }
}

extension AgentModeViewModel {
    func effectiveWorkflowAvailability(
        for workflow: AgentWorkflowDefinition, session: TabSession? = nil, scope: AgentSessionRuntimeStore.Scope? = nil
    ) -> AgentWorkflowAvailability {
        let owner = scope ?? runtimeSessionStore
        return .current(
            workflow, routeToolSupport: owner.executableHost?.effectiveWorkflowRouteToolSupport ?? .none,
            sessionPolicy: (session ?? (owner === runtimeSessionStore ? activeSession : nil))?.workflowSessionPolicy ?? .init()
        )
    }
}
