import Foundation
import OSLog
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

private let firstSendLog = Logger(subsystem: "com.repoprompt.agents", category: "FirstSend")

private typealias PublicationRejection = (attempt: Int, disposition: DomainCommandDisposition, code: DomainCommandErrorCode?)

private func logFirstSendFailure(_ error: Error, stage: String, rejection: PublicationRejection?) {
    let failure = (error as? AgentHostWorkspaceResources.Failure).map { String(describing: $0) }
        ?? String(describing: type(of: error))
    let code = rejection?.code?.rawValue ?? "none"
    let disposition = rejection?.disposition.rawValue ?? "none"
    firstSendLog.error(
        """
        First send refused at \(stage, privacy: .public): \(failure, privacy: .public) \
        attempt=\(rejection?.attempt ?? 0, privacy: .public) disposition=\(disposition, privacy: .public) \
        workspaceError=\(code, privacy: .public)
        """
    )
}

extension AgentSessionRuntimeHost {
    /// Complete a creation claim through canonical carrier publication, initial worktree effects and
    /// the persistence owner's configured first save. The caller installs its pending-start
    /// cancellation before entering this operation; neither a carrier CAS nor its snapshot
    /// grants provider admission. A committed carrier is never rolled back or replayed on refusal.
    func prepareFreshCreation(
        submission: AgentSessionComposerSubmitClaim, draftCarrier: ComposeTabState? = nil
    ) async throws -> (command: AgentSessionRuntimeStore.Command, stopFence: AgentRunStartStopFence) {
        let session = submission.sourceSession
        guard let resources = workspaceActivation, resources.isCurrent else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let authority = resources.authority
        func workspaceOwnerIsCurrent() -> Bool {
            resources.isCurrent && (draftCarrier != nil || resources.isPresenterCurrent)
        }
        guard submission.scope === scope, submission.command == nil,
              let initialLocation = submission.attempt.target.expectedInitialStartLocation,
              session.pendingInitialStartLocation == initialLocation,
              scope.submissions.isCurrent(submission), session.activeAgentSessionID == nil,
              session.persistentSessionBindingIdentity == nil,
              let membership = scope.membership(of: session), membership.permitsBindingPreparation,
              let workspaceID = resources.key.owner.workspaceID,
              scope.persistence.composition?.canonicalStorage?.workspaceID == workspaceID,
              authority.windowID == routeID, !route.isClosing, workspaceOwnerIsCurrent(), !Task.isCancelled
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        if initialLocation != .local, resources.catalogFileLease == nil {
            throw AgentHostWorkspaceResources.Failure.workspaceFilesUnavailable
        }
        submission.cancellation.retainProducer()
        if initialLocation != .local {
            submission.cancellation.ownsInitialPreparation(on: session)
            session.isPreparingInitialWorktree = true
        }
        defer {
            if session.composerStartCancellation === submission.cancellation { session.isPreparingInitialWorktree = false }
            submission.cancellation.releaseProducer()
        }
        let unboundStop = AgentRunStartStopFence(session: session)
        // Use the same per-workspace mutation owner as background and MCP creation.
        // A CAS still fences changes from writers that already held a snapshot.
        let admission = try await WorkspaceAgentAdmissionCoordinator.shared.acquire(
            workspaceID: workspaceID, admissionID: submission.attempt.id
        )
        defer { admission.release() }
        guard let snapshot = await authority.canonicalWorkspaceSnapshot(workspaceID) else {
            throw WorkspaceOpeningAvailability.documentUnavailable
        }
        if draftCarrier != nil { try FirstSendWorkspaceFailure.checkHealth(snapshot.health) }
        try await WorkspaceOpeningAvailability.requireAvailable(snapshot)
        // Decode the captured revision off the main actor. Recheck the unbound editor
        // after preparation, before allocating a session or changing its binding.
        let preparation = authority.documentPreparation
        let baselineWorkspace = try await preparation.workspaceForAgentCreation(from: snapshot.document)
        guard !Task.isCancelled, !route.isClosing,
              workspaceOwnerIsCurrent(),
              membership.permitsBindingPreparation, scope.submissions.isCurrent(submission),
              unboundStop.permitsStart(of: session), session.activeAgentSessionID == nil,
              session.runID == nil, session.activeRunOwnership == nil, !session.runState.isActive,
              snapshot.document.workspaceID == workspaceID
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        // Once a revision contains the draft, a later removal must win.
        var draftWasPublished = false
        func draftToInsert(
            in workspace: WorkspaceModel, document: DomainWorkspaceDocument
        ) throws -> WorkspaceDocumentPreparation.DraftInsertion? {
            let matches = workspace.composeTabs.indices.filter { workspace.composeTabs[$0].id == session.tabID }
            guard workspace.id == workspaceID, !workspace.stashedTabs.contains(where: { $0.tab.id == session.tabID }) else {
                throw AgentHostWorkspaceResources.Failure.contextUnavailable
            }
            if let index = matches.first {
                guard matches.count == 1, workspace.composeTabs[index].activeAgentSessionID == nil else {
                    throw AgentHostWorkspaceResources.Failure.contextUnavailable
                }
                draftWasPublished = true
                return nil
            }
            guard !draftWasPublished, session.isUnsentForegroundComposer, let draftCarrier, draftCarrier.id == session.tabID,
                  draftCarrier.activeAgentSessionID == nil else { throw AgentHostWorkspaceResources.Failure.contextUnavailable }
            return .init(draft: draftCarrier, legacyTab: document.metadata.contexts.isEmpty ? workspace.composeTabs.first : nil)
        }
        var insertion = try draftToInsert(in: baselineWorkspace, document: snapshot.document)

        /// A draft may be absent until its first autosave. Once present, every
        /// attempted publication must still refer to the same unbroken tab.
        func canRebase(on latest: DomainWorkspaceSnapshot, from baseline: DomainWorkspaceSnapshot) -> Bool {
            guard latest.health.acceptsMutations else { return false }
            if draftCarrier != nil {
                return latest.isInSameTabOrPlacementLineage(as: baseline, contextID: session.tabID)
            }
            return latest.isInSameContextExecutionLineage(as: baseline, contextID: session.tabID)
        }

        // No suspension between allocation, binding installation, and creation admission. The
        // existing submission cancellation is already installed and follows this first binding.
        let allocation = AgentSessionCreationClaim(workspaceID: workspaceID)
        session.beginPersistentBindingTransition()
        session.installPersistentSessionBinding(.init(
            tabID: session.tabID, sessionID: allocation.sessionID, workspaceID: workspaceID
        ))
        guard let creation = session.acceptFreshCreation(allocation, workspaceID: workspaceID) else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let command = try scope.admit(session: session, expectedWorkspaceID: workspaceID, requirement: .creation(creation))
        scope.submissions.bindFirstSendInPlace(submission, writer: command.writer)
        let stop = AgentRunStartStopFence(session: session)
        func requireOrigin() throws {
            try command.requireCurrent()
            guard !Task.isCancelled, !route.isClosing, workspaceOwnerIsCurrent(),
                  scope.submissions.isCurrent(submission), stop.permitsStart(of: session)
            else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        }
        var publicationMayHaveCommitted = false
        var stage = "carrier publication"
        var rejection: PublicationRejection?
        do {
            let maxPublicationAttempts = 4
            var currentSnapshot = snapshot
            var published = false
            for attempt in 0 ..< maxPublicationAttempts {
                let document = try await preparation.bindingAgentSession(
                    allocation.sessionID, to: session.tabID, in: currentSnapshot.document, inserting: insertion
                )
                try requireOrigin()
                publicationMayHaveCommitted = true
                let publication = try await authority.replaceWorkingFailClosed(
                    document, expectedWorkspaceRevision: currentSnapshot.revisions.workingRevision
                )
                if publication.errorCode == nil,
                   [.applied, .unchanged, .deduplicated].contains(publication.disposition)
                {
                    rejection = nil
                    published = true
                    break
                }
                publicationMayHaveCommitted = false
                rejection = (attempt + 1, publication.disposition, publication.errorCode)
                try requireOrigin()
                if draftCarrier != nil { try FirstSendWorkspaceFailure.checkPublication(publication) }
                guard publication.disposition == .conflict,
                      publication.errorCode == .stateConflict,
                      attempt + 1 < maxPublicationAttempts,
                      let latest = await authority.store.agentCarrierRebaseSnapshot(
                          workspaceID: workspaceID, contextID: session.tabID,
                          sinceWorkingRevision: snapshot.revisions.workingRevision
                      ),
                      canRebase(on: latest, from: currentSnapshot)
                else {
                    throw AgentHostWorkspaceResources.Failure.contextUnavailable
                }
                try requireOrigin()
                let latestWorkspace = try await preparation.workspaceForAgentCreation(from: latest.document)
                try requireOrigin()
                currentSnapshot = latest
                insertion = try draftToInsert(in: latestWorkspace, document: latest.document)
            }
            guard published else {
                throw AgentHostWorkspaceResources.Failure.contextUnavailable
            }
            if initialLocation != .local {
                stage = "worktree preparation"
                try requireOrigin()
                let admission = try await resources.captureWorktreeAdmission(command: command, route: route)
                try requireOrigin()
                try await scope.worktrees.prepareInitialExecutionLocation(
                    initialLocation, admission: admission,
                    sessionName: scope.persistence.composition?.displayName(session.tabID) ?? "Agent",
                    operationIsCurrent: { (try? requireOrigin()) != nil },
                    revalidateResources: admission.resources.awaitRootReadiness
                )
                try requireOrigin()
                try await admission.resources.awaitRootReadiness()
                try requireOrigin()
                session.pendingInitialStartLocation = .local
            }
            // An explicit withdrawal can leave a committed carrier usable for the restored
            // draft. An invalidated start without that receipt also fences the configured save.
            stage = "configured save"
            if !submission.cancellation.isWithdrawn { try requireOrigin() }
            try command.requireCurrent()
            guard workspaceOwnerIsCurrent(),
                  case .durablySaved = await scope.persistence.commitConfiguredCreation(creation, writer: command.writer)
            else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            // The creation capability is intentionally consumed by the durable acknowledgement.
            // Admit restored execution ONLY on that same writer, never by resolving today's owner.
            stage = "dispatch admission"
            let restored = try command.writer.admitCommand().get()
            try restored.requireCurrent()
            guard !Task.isCancelled, !route.isClosing, workspaceOwnerIsCurrent(),
                  scope.submissions.isCurrent(submission), stop.permitsStart(of: session)
            else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            // The caller forwards this original pending-start fence into RunStart options;
            // recreating it after capture would adopt a Stop that arrived during preparation.
            return (restored, stop)
        } catch {
            if !submission.cancellation.isWithdrawn {
                logFirstSendFailure(error, stage: stage, rejection: rejection)
            }
            if command.writer.ownsPersistentClaim {
                if draftCarrier != nil, !publicationMayHaveCommitted, session.creationHandleIsCurrent(creation) {
                    // A request cancelled before publication can retry in the same draft.
                    session.beginPersistentBindingTransition()
                    session.installPersistentSessionBinding(nil)
                } else {
                    // A possibly committed carrier or an acknowledged save stays intact.
                    session.failCreationPreparation(creation, message: "Couldn’t finish preparing this chat.")
                }
            }
            throw error
        }
    }
}
