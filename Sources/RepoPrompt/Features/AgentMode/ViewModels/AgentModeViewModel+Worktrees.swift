import Foundation
import MCP
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension AgentModeViewModel {
    func worktreeBindingState(
        forAgentSessionID sessionID: UUID,
        tabID: UUID?,
        resolutionSnapshot: PersistentBindingResolutionSnapshot
    ) -> AgentSessionWorktreeBindingState {
        switch persistentBindingResolution(for: sessionID, using: resolutionSnapshot) {
        case let .unique(authoritativeTabID):
            if let live = sessions[authoritativeTabID], live.activeAgentSessionID == sessionID {
                return .current(for: live)
            }
            // Retain the scalar API's explicit-tab compatibility for a unique
            // persisted claim whose live session has not yet joined the map.
            if let tabID, let live = sessions[tabID], live.activeAgentSessionID == sessionID {
                return .current(for: live)
            }
            return .unhydrated
        case .notFound, .ambiguous:
            return .unavailable
        }
    }

    func worktreeBindingState(
        forAgentSessionID sessionID: UUID,
        tabID: UUID? = nil
    ) -> AgentSessionWorktreeBindingState {
        worktreeBindingState(
            forAgentSessionID: sessionID,
            tabID: tabID,
            resolutionSnapshot: makePersistentBindingResolutionSnapshot(for: [sessionID])
        )
    }

    /// Resolves a set of session IDs against one immutable authority snapshot.
    /// Callers that project many tabs must use this instead of repeating the
    /// scalar lookup, which would rebuild live and persisted claims per session.
    func worktreeBindingStates(
        forAgentSessionIDs sessionIDs: Set<UUID>
    ) -> [UUID: AgentSessionWorktreeBindingState] {
        guard !sessionIDs.isEmpty else { return [:] }
        let snapshot = makePersistentBindingResolutionSnapshot()
        return Dictionary(uniqueKeysWithValues: sessionIDs.map { sessionID in
            guard case let .unique(tabID) = persistentBindingResolution(for: sessionID, using: snapshot) else {
                return (sessionID, AgentSessionWorktreeBindingState.unavailable)
            }
            let state = sharedLiveOwnerWorktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
                ?? worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID, resolutionSnapshot: snapshot)
            return (sessionID, state)
        })
    }

    /// A workspace can have a peer writer even after successful adoption. Only nil permits
    /// local lookup or hydration. An ambiguous or stale writer must fail closed.
    func sharedLiveOwnerWorktreeBindingState(
        forAgentSessionID sessionID: UUID,
        tabID: UUID?
    ) -> AgentSessionWorktreeBindingState? {
        let refused = refusedWorkspaceActivationOwner
        guard refused != nil || canonicalWorkspaceHostPreparation != nil else { return nil }
        let resolution = runtimeSessionStore.resolveWriter(sessionID: sessionID)
        if refused == nil {
            switch resolution {
            case .unavailable(.absent): return nil
            case let .unique(writer) where writer.scope === runtimeSessionStore: return nil
            case .unique: break
            case .unavailable, .conflicting: return .unavailable
            }
        }
        guard case let .unique(writer) = resolution,
              let workspaceID = (refused ?? sessionIndexOwner)?.workspaceID,
              writer.binding.workspaceID == workspaceID,
              let manager = workspaceManager, manager.activeWorkspaceID == workspaceID,
              tabID == writer.binding.tabID,
              manager.composeTab(for: .init(workspaceID: workspaceID, tabID: writer.binding.tabID))?.activeAgentSessionID == sessionID,
              let query = writer.query(), query.commandRejection == nil,
              writer.session.hasLoadedPersistedState,
              !writer.session.worktreeBindingTransitionInProgress,
              let host = writer.scope.executableHost,
              let activation = host.workspaceActivation,
              activation.owns(scope: writer.scope, route: host.route),
              let lease = activation.catalogFileLease,
              lease.rootsAreCurrent,
              lease.resources.files === promptManager?.workspaceFileContextStore
        else { return .unavailable }
        return .hydrated(writer.session.worktreeBindings)
    }

    func mcpWorktreeBindingState(sessionID: UUID, tabID: UUID?) -> AgentSessionWorktreeBindingState {
        if let shared = sharedLiveOwnerWorktreeBindingState(
            forAgentSessionID: sessionID,
            tabID: tabID
        ) {
            return shared
        }
        return worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
    }

    func worktreeBindings(forAgentSessionID sessionID: UUID, tabID: UUID? = nil) -> [AgentSessionWorktreeBinding] {
        worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID).bindings ?? []
    }

    func releaseSessionWorktreeOwnership(sessionID: UUID?) async {
        guard let sessionID, let workspaceFileContextStore else { return }
        await WorkspaceRootBindingProjectionMaterializer(store: workspaceFileContextStore).release(sessionID: sessionID)
    }

    func resolveWorktreeBindingStateEnsuringOwnership(
        sessionID: UUID,
        tabID: UUID?
    ) async -> AgentSessionWorktreeBindingState {
        if let shared = sharedLiveOwnerWorktreeBindingState(
            forAgentSessionID: sessionID,
            tabID: tabID
        ) {
            // A replica can verify the writer's ownership, but must never replace or release it.
            guard case let .hydrated(bindings) = shared, !bindings.isEmpty else { return shared }
            do {
                try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
            } catch {
                return .unavailable
            }
            guard let store = promptManager?.workspaceFileContextStore,
                  await store.sessionWorktreeOwnershipCovers(
                      ownerID: sessionID,
                      bindingFingerprint: AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(bindings),
                      physicalRootPaths: Set(bindings.map(\.worktreeRootPath))
                  ),
                  store === promptManager?.workspaceFileContextStore,
                  sharedLiveOwnerWorktreeBindingState(forAgentSessionID: sessionID, tabID: tabID) == shared
            else { return .unavailable }
            return shared
        }
        guard let tabID else { return .unavailable }
        if let live = sessions[tabID], live.activeAgentSessionID == sessionID,
           let blocked = AgentSessionWorktreeBindingState.lookupRefusal(for: live)
        {
            return blocked
        }
        let session = await ensureSessionReady(tabID: tabID)
        guard session.activeAgentSessionID == sessionID,
              !session.worktreeBindingTransitionInProgress
        else { return .unavailable }
        let state = worktreeBindingState(forAgentSessionID: sessionID, tabID: tabID)
        guard case let .hydrated(bindings) = state else { return state }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
        } catch {
            return .unavailable
        }
        guard let store = promptManager?.workspaceFileContextStore else { return .unavailable }
        let materializer = WorkspaceRootBindingProjectionMaterializer(store: store)
        if bindings.isEmpty {
            await materializer.release(sessionID: sessionID)
            return state
        }
        guard let projection = await materializer.materialize(sessionID: sessionID, bindings: bindings),
              projection.isFullyMaterialized
        else {
            return .unavailable
        }
        return state
    }

    @discardableResult
    func commitWorktreeBindings(
        _ bindings: [AgentSessionWorktreeBinding],
        to session: TabSession
    ) -> [AgentSessionWorktreeBinding] {
        let previous = session.worktreeBindings
        guard previous != bindings else { return previous }
        // Read before the mutation so the notification below can compare effective labels rather
        // than binding fields: this is the single mutation point for a session's worktree binding.
        let previousLocation = agentSessionLinkLocationProjection(forTabID: session.tabID)
        session.worktreeBindings = bindings
        publishWorktreeBindingChange(to: session, from: previousLocation)
        return previous
    }

    private func publishWorktreeBindingChange(
        to session: TabSession,
        from previousLocation: AgentSessionLinkLocationProjection?
    ) {
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: session.tabID)
        presentWorktreeBindingChange(to: session, from: previousLocation)
    }

    private func presentWorktreeBindingChange(
        to session: TabSession, from previousLocation: AgentSessionLinkLocationProjection?
    ) {
        updateWorktreeBindingSummariesInIndex(for: session)
        syncComposerUIState(tabID: session.tabID)
        syncSidebarUIState(refresh: true, reason: .metadataUpdated)
        ui.statusPills.update(makeStatusPillsSnapshot())
        notifyAgentSessionLinkLocationChange(forTabID: session.tabID, from: previousLocation)
    }

    func installWorktreeComposition(_ runtime: AgentSessionWorktreeRuntime) {
        runtime.captureResources = { [weak self] command in
            guard let self, workspaceManager?.activeWorkspaceID == command.identity.workspaceID,
                  let manager = workspaceManager else { return nil }
            let store = promptManager?.workspaceFileContextStore
            let paths = manager.activeWorkspace?.repoPaths
            let storageDirectory = manager.activeWorkspace?.customStoragePath
            let fallback = workspacePathProvider()
            return .init(store: store, fallbackWorkspacePath: fallback, declaredRepoPaths: paths ?? [], storageDirectory: storageDirectory, awaitRootReadiness: { [weak manager] in
                guard manager != nil else { throw AgentSessionWorktreeRuntime.TransitionError.stale }
            }, isCurrent: { [weak self, weak manager] in
                guard let self, let manager else { return false }
                return workspaceManager === manager
                    && manager.activeWorkspaceID == command.identity.workspaceID
                    && manager.activeWorkspace?.repoPaths == paths
                    && manager.activeWorkspace?.customStoragePath == storageDirectory
                    && promptManager?.workspaceFileContextStore === store
                    && workspacePathProvider() == fallback
            })
        }
        runtime.presentation = .init(
            gateChanged: { [weak self] session in
                self?.syncComposerUIState(tabID: session.tabID)
                if let self { ui.statusPills.update(makeStatusPillsSnapshot()) }
            },
            location: { [weak self] session in self?.agentSessionLinkLocationProjection(forTabID: session.tabID) },
            bindingsChanged: { [weak self] session, previous in self?.presentWorktreeBindingChange(to: session, from: previous) },
            recoveryChanged: { [weak self] _ in self?.syncTranscriptUIState() }
        )
    }

    typealias ExecutionLocationTransitionError = AgentSessionWorktreeRuntime.TransitionError

    private struct ExecutionLocationContext {
        let logicalRoot: WorkspaceRootRef
        let repo: GitRepoDescriptor
    }

    func availableExecutionWorktrees(for tabID: UUID) async throws -> [AgentExecutionWorktreeSelection] {
        guard executionLocationProps(tabID: tabID) != nil else {
            throw ExecutionLocationTransitionError.unavailable("Execution location is unavailable for this tab.")
        }
        let context = try await executionLocationContext()
        let localPath = CheckoutPathIdentity(context.logicalRoot.standardizedFullPath)
        let selections = try await VCSService.shared.listGitWorktrees(at: context.repo.rootURL)
            .filter { CheckoutPathIdentity($0.path) != localPath }
            .map(Self.executionWorktreeSelection(from:))
        return Self.dedupedExecutionWorktreeSelections(selections)
            .sorted { lhs, rhs in
                if lhs.isPrunable != rhs.isPrunable {
                    return !lhs.isPrunable
                }
                let labelOrder = lhs.label.localizedCaseInsensitiveCompare(rhs.label)
                return labelOrder == .orderedSame ? lhs.path < rhs.path : labelOrder == .orderedAscending
            }
    }

    func selectExecutionLocation(
        _ choice: InitialStartLocation,
        for tabID: UUID,
        confirmedChange: ExecutionLocationChangeConfirmation? = nil
    ) async -> ExecutionLocationChangeResult {
        if isEligibleForInitialStartLocation(tabID: tabID, session: sessions[tabID]) {
            selectInitialStartLocation(choice, for: tabID)
            return .applied
        }
        guard tabID == currentTabID,
              let presentingSession = sessions[tabID],
              let props = executionLocationProps(tabID: tabID),
              props.isEnabled,
              let sessionID = presentingSession.activeAgentSessionID
        else {
            return .blocked("This thread cannot change execution location right now.")
        }
        func presentationIsCurrent() -> Bool {
            tabID == currentTabID
                && sessions[tabID] === presentingSession
                && presentingSession.activeAgentSessionID == sessionID
                && executionLocationProps(tabID: tabID)?.isEnabled == true
        }
        let admission: AgentSessionWorktreeRuntime.Admission
        do {
            admission = try await admitWorktreeTransition(forSessionID: sessionID)
        } catch {
            guard presentationIsCurrent() else { return .blocked("This thread cannot change execution location right now.") }
            return .blocked((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        guard presentationIsCurrent() else {
            return .blocked("This thread cannot change execution location right now.")
        }
        let session = admission.session
        let previousPrimary = Self.primaryExecutionBinding(in: admission.bindings, fallbackWorkspacePath: admission.resources.fallbackWorkspacePath)
        switch choice {
        case .local where previousPrimary == nil:
            return .unchanged
        case let .existingWorktree(selection) where previousPrimary?.worktreeID == selection.worktreeID:
            return .unchanged
        default:
            break
        }
        let requiredConfirmation: ExecutionLocationChangeConfirmation = session.runState.isActive ? .activeRunStop : .startedThreadRestart
        guard confirmedChange == requiredConfirmation else {
            return .confirmationRequired(requiredConfirmation)
        }
        guard !session.isChangingExecutionLocation else {
            return .blocked("An execution-location change is already in progress.")
        }
        let gateOwner = UUID()
        session.isChangingExecutionLocation = true
        session.executionLocationChangeOwner = gateOwner
        syncComposerUIState(tabID: tabID)
        ui.statusPills.update(makeStatusPillsSnapshot())
        defer {
            if session.executionLocationChangeOwner == gateOwner {
                session.isChangingExecutionLocation = false
            }
            if sessions[tabID] === session, tabID == currentTabID {
                syncComposerUIState(tabID: tabID)
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
        }
        var createdWorktree: GitWorktreeDescriptor?
        do {
            let desiredBindings: [AgentSessionWorktreeBinding]
            switch choice {
            case .local:
                desiredBindings = admission.bindings.filter { $0.id != previousPrimary?.id }
            case .newWorktree, .existingWorktree:
                let prepared = try await prepareStartedExecutionLocationBinding(
                    choice, admission: admission,
                    source: choice == .newWorktree ? "agent_ui.location_change_new" : "agent_ui.location_change_existing"
                )
                desiredBindings = prepared.bindings
                createdWorktree = prepared.created
            }
            _ = try await admission.command.writer.scope.worktrees.transition(
                desiredBindings, admission: admission,
                intent: .userExecutionLocationChange(confirmation: confirmedChange)
            )
            return .applied
        } catch let ExecutionLocationTransitionError.confirmationRequired(confirmation) {
            if let createdWorktree {
                return .blocked(ExecutionLocationTransitionError.retainedWorktree(path: createdWorktree.path, underlying: "The thread now requires \(confirmation) confirmation.").localizedDescription)
            }
            return .confirmationRequired(confirmation)
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if let createdWorktree {
                if let partial = error as? AgentSessionWorktreeRuntime.PartialTransition, partial.bindingsPublished {
                    return .blocked("\(detail) The created worktree remains at \(createdWorktree.path).")
                }
                return .blocked(ExecutionLocationTransitionError.retainedWorktree(path: createdWorktree.path, underlying: detail).localizedDescription)
            }
            return .blocked(detail)
        }
    }

    /// Canonical hosts borrow their own workspace activation; legacy presenters keep the synchronous
    /// adapter. Admission failures propagate so callers can report the canonical refusal; callers
    /// must revalidate their own presentation currency after the suspension.
    func admitWorktreeTransition(forSessionID sessionID: UUID) async throws -> AgentSessionWorktreeRuntime.Admission {
        guard let command = try runtimeCommand(sessionID: sessionID) else {
            throw AgentSessionWorktreeRuntime.TransitionError.unavailable("This thread has no available execution-location writer.")
        }
        let admission = try await command.writer.scope.worktrees.admitForExecution(command)
        guard admission.command.writer.scope === runtimeSessionStore else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        try admission.requireCurrent()
        return admission
    }

    @discardableResult
    func transitionWorktreeBindings(
        _ desiredBindings: [AgentSessionWorktreeBinding],
        forSessionID sessionID: UUID,
        intent: WorktreeBindingTransitionIntent,
        invocation: WorktreeBindingMutationInvocationIdentity? = nil,
        creationHandle: AgentSessionCreationHandle? = nil,
        startupContext: WorktreeStartupContext? = nil,
        initializationHintsByBindingID: [String: WorkspaceRootMaterializationHint] = [:],
        beforeCommit: (@MainActor () async throws -> Void)? = nil,
        revalidateAuthority: (@MainActor () async throws -> Void)? = nil,
        commitAuthority: (@MainActor (@MainActor () throws -> Void) throws -> Void)? = nil,
        afterCommit: (@MainActor () -> Void)? = nil
    ) async throws -> [AgentSessionWorktreeBinding] {
        let command: AgentSessionRuntimeStore.Command
        do {
            guard let admitted = try runtimeCommand(
                sessionID: sessionID, requirement: creationHandle.map { .creation($0) } ?? .restored
            ) else { throw MCPError.invalidParams("The requested agent session is not currently available.") }
            command = admitted
        } catch {
            throw MCPError.invalidParams("The requested agent session has no available restored or creation writer. \(error.localizedDescription)")
        }
        return try await command.writer.scope.worktrees.transition(
            desiredBindings, command: command, intent: intent,
            startupContext: startupContext, initializationHintsByBindingID: initializationHintsByBindingID,
            beforeCommit: beforeCommit, revalidateAuthority: revalidateAuthority,
            commitAuthority: commitAuthority, afterCommit: afterCommit
        )
    }

    static func executionRootMappings(_ bindings: [AgentSessionWorktreeBinding]) -> [String: ExecutionDestinationIdentity] {
        bindings.reduce(into: [:]) { mappings, binding in
            let logical = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath) ?? binding.logicalRootPath
            mappings[logical] = ExecutionDestinationIdentity(
                repositoryID: binding.repositoryID,
                worktreeID: binding.worktreeID,
                path: AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.worktreeRootPath) ?? binding.worktreeRootPath
            )
        }
    }

    struct ExecutionDestinationIdentity: Equatable {
        let repositoryID: String?
        let worktreeID: String?
        let path: String?
    }

    private func executionLocationContext(
        admission: AgentSessionWorktreeRuntime.Admission? = nil
    ) async throws -> ExecutionLocationContext {
        let primaryRoot: String
        let visibleRoots: [WorkspaceRootRef]
        if let admission {
            try admission.requireCurrent()
            guard let root = admission.resources.declaredRepoPaths.first else {
                throw ExecutionLocationTransitionError.unavailable("Execution location requires an active project workspace.")
            }
            primaryRoot = root
            visibleRoots = try await admission.resources.logicalRoots()
        } else {
            guard let workspace = workspaceManager?.activeWorkspace,
                  let root = workspace.repoPaths.first, let promptManager
            else {
                throw ExecutionLocationTransitionError.unavailable("Execution location requires an active project workspace.")
            }
            primaryRoot = root
            visibleRoots = await promptManager.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
        }
        let primaryPath = AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath((primaryRoot as NSString).expandingTildeInPath) ?? primaryRoot
        try admission?.requireCurrent()
        guard let logicalRoot = visibleRoots.first(where: {
            (AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.standardizedFullPath) ?? $0.standardizedFullPath) == primaryPath
        }) else {
            throw ExecutionLocationTransitionError.unavailable("Load the primary workspace root before selecting an execution location.")
        }
        guard let resolvedRepo = await VCSService.shared.resolveRepo(from: URL(fileURLWithPath: primaryPath)),
              resolvedRepo.backendKind == .git
        else {
            throw ExecutionLocationTransitionError.unavailable("Existing and new worktrees require a Git-backed primary workspace root.")
        }
        try admission?.requireCurrent()
        return ExecutionLocationContext(logicalRoot: logicalRoot, repo: GitRepoDescriptor(rootURL: resolvedRepo.rootURL))
    }

    private func executionWorktreeVisualIdentity(_ worktree: GitWorktreeDescriptor, session: TabSession) throws -> WorktreeVisualIdentity {
        let label = GitWorktreeDisplayLabelHumanizer.seededVisualIdentityLabel(
            sessionName: resolvedSessionDisplayName(for: session.tabID),
            worktreeName: worktree.name, branch: worktree.branch, isMain: worktree.isMain
        )
        return try GlobalSettingsStore.shared.ensureWorktreeVisualIdentity(
            repositoryID: worktree.repository.repositoryID, worktreeID: worktree.worktreeID, label: label
        )
    }

    private func prepareStartedExecutionLocationBinding(
        _ choice: InitialStartLocation,
        admission: AgentSessionWorktreeRuntime.Admission,
        source: String
    ) async throws -> (bindings: [AgentSessionWorktreeBinding], created: GitWorktreeDescriptor?) {
        func validateOrigin() async throws {
            try admission.requireCurrent()
            try await admission.resources.validatePlacement?()
            try admission.requireCurrent()
        }
        try admission.requireCurrent()
        let session = admission.session
        let sessionID = admission.command.identity.sessionID
        let previousBindings = admission.bindings
        let context = try await executionLocationContext(admission: admission)
        let existingWorktrees = try await VCSService.shared.listGitWorktrees(at: context.repo.rootURL)
        try await validateOrigin()
        var createdWorktree: GitWorktreeDescriptor?
        let worktree: GitWorktreeDescriptor
        switch choice {
        case .local:
            return (previousBindings, nil)
        case .newWorktree:
            let plan = try GitWorktreeDefaultPathPlanner.planAgentStart(repoRoot: context.repo.rootPath, worktrees: existingWorktrees, sessionID: sessionID)
            worktree = try await VCSService.shared.createGitWorktree(
                request: plan.createRequest, at: context.repo.rootURL,
                beforeCommit: { @MainActor in try await validateOrigin() }
            )
            createdWorktree = worktree
        case let .existingWorktree(selection):
            guard let selected = existingWorktrees.first(where: {
                $0.repository.repositoryID == selection.repositoryID && $0.worktreeID == selection.worktreeID
            }), !selected.isPrunable else {
                throw ExecutionLocationTransitionError.unavailable("The selected existing worktree is no longer available.")
            }
            worktree = selected
        }
        do {
            try admission.requireCurrent()
            let identity = try executionWorktreeVisualIdentity(worktree, session: session)
            let previous = previousBindings.first { binding in
                AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath) == AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(context.logicalRoot.standardizedFullPath)
            }
            let binding = AgentSessionWorktreeBinding(
                id: previous?.id ?? UUID().uuidString,
                worktree: worktree,
                logicalRootPath: context.logicalRoot.standardizedFullPath,
                logicalRootName: context.logicalRoot.name,
                visualLabel: identity.label,
                visualColorHex: identity.colorHex,
                source: source
            )
            var desiredBindings = previousBindings.filter {
                AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath($0.logicalRootPath) != AgentWorktreeRuntimeWorkspaceResolver.standardizedWorkspacePath(binding.logicalRootPath)
            }
            desiredBindings.append(binding)
            try admission.requireCurrent()
            return (desiredBindings, createdWorktree)
        } catch {
            if let createdWorktree {
                throw ExecutionLocationTransitionError.retainedWorktree(
                    path: createdWorktree.path,
                    underlying: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            }
            throw error
        }
    }

    func updateWorktreeBindingSummariesInIndex(for session: TabSession) {
        guard let sessionID = session.activeAgentSessionID,
              var entry = ownerValidatedSessionIndex[sessionID]
        else {
            return
        }
        entry.worktreeBindingSummaries = session.worktreeBindings.worktreeBindingSummaries
        applyLocalSessionIndexUpsert(entry)
    }

    func updateWorktreeMergeSummariesInIndex(for session: TabSession) {
        guard let sessionID = session.activeAgentSessionID,
              var entry = ownerValidatedSessionIndex[sessionID]
        else {
            return
        }
        entry.activeWorktreeMergeSummaries = session.worktreeMergeOperations.activeWorktreeMergeSummaries
        applyLocalSessionIndexUpsert(entry)
    }
}
