import Foundation
import OSLog
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

private let firstSendLog = Logger(subsystem: "com.repoprompt.agents", category: "FirstSend")

private struct FreshCreationCarrierPatcher {
    private let tabID: UUID
    private let sessionID: UUID
    private let preparation: WorkspaceDocumentPreparation
    private let draftCarrierJSON: Data?
    private var draftMayBeInserted: Bool

    init(
        snapshot: DomainWorkspaceSnapshot,
        tabID: UUID,
        sessionID: UUID,
        isUnsentForegroundComposer: Bool,
        draftCarrier: ComposeTabState?,
        preparation: WorkspaceDocumentPreparation
    ) throws {
        self.tabID = tabID
        self.sessionID = sessionID
        self.preparation = preparation
        let existsInSnapshot = snapshot.document.metadata.contexts.contains { $0.identity.contextID == tabID }
        draftMayBeInserted = !existsInSnapshot
        if existsInSnapshot {
            guard let existing = snapshot.document.metadata.contexts.first(where: { $0.identity.contextID == tabID }),
                  existing.activeAgentSessionID == nil
            else { throw AgentHostWorkspaceResources.Failure.contextUnavailable }
            draftCarrierJSON = nil
        } else {
            guard isUnsentForegroundComposer, let draftCarrier, draftCarrier.id == tabID,
                  draftCarrier.activeAgentSessionID == nil
            else { throw AgentHostWorkspaceResources.Failure.contextUnavailable }
            draftCarrierJSON = try JSONEncoder().encode(draftCarrier)
        }
    }

    mutating func patch(in targetDocument: DomainWorkspaceDocument) async throws -> DomainWorkspaceDocument {
        if targetDocument.metadata.contexts.contains(where: { $0.identity.contextID == tabID }) {
            draftMayBeInserted = false
        }
        do {
            return try await preparation.bindingAgentTab(
                in: targetDocument,
                tabID: tabID,
                sessionID: sessionID,
                modified: Date(),
                insertingDraftJSON: draftMayBeInserted ? draftCarrierJSON : nil
            )
        } catch let error as DomainWorkspaceDocumentError {
            if case .invalidContext = error {
                throw AgentHostWorkspaceResources.Failure.contextUnavailable
            }
            throw error
        }
    }

    static func canRebase(
        from snapshot: DomainWorkspaceSnapshot,
        to latest: DomainWorkspaceSnapshot,
        hasDraftCarrier: Bool
    ) -> Bool {
        guard hasDraftCarrier else { return latest.isInSameExecutionLineage(as: snapshot) }
        let before = snapshot.document.metadata
        let after = latest.document.metadata
        return latest.health.acceptsMutations && latest.document.fileURL == snapshot.document.fileURL
            && after.workspaceID == before.workspaceID && after.repoPaths == before.repoPaths
            && after.customStoragePath == before.customStoragePath && after.isSystemWorkspace == before.isSystemWorkspace
            && after.isEphemeral == before.isEphemeral && after.consolidatedIntoWorkspaceID == before.consolidatedIntoWorkspaceID
    }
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
        try await WorkspaceOpeningAvailability.requireAvailable(snapshot)
        guard !Task.isCancelled, !route.isClosing,
              workspaceOwnerIsCurrent(),
              membership.permitsBindingPreparation, scope.submissions.isCurrent(submission),
              unboundStop.permitsStart(of: session), session.activeAgentSessionID == nil,
              session.runID == nil, session.activeRunOwnership == nil, !session.runState.isActive,
              snapshot.document.workspaceID == workspaceID
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }

        // Validate and patch only the single target tab directly on the canonical JSON, avoiding
        // full-workspace model decodes/re-encodes that stall on multi-thousand-tab workspaces.
        let allocation = AgentSessionCreationClaim(workspaceID: workspaceID)
        var carrierPatcher = try FreshCreationCarrierPatcher(
            snapshot: snapshot,
            tabID: session.tabID,
            sessionID: allocation.sessionID,
            isUnsentForegroundComposer: session.isUnsentForegroundComposer,
            draftCarrier: draftCarrier,
            preparation: authority.documentPreparation
        )
        var currentDocument = try await carrierPatcher.patch(in: snapshot.document)
        guard !Task.isCancelled, !route.isClosing,
              workspaceOwnerIsCurrent(),
              membership.permitsBindingPreparation, scope.submissions.isCurrent(submission),
              unboundStop.permitsStart(of: session), session.activeAgentSessionID == nil,
              session.runID == nil, session.activeRunOwnership == nil, !session.runState.isActive,
              snapshot.document.workspaceID == workspaceID
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }

        // No suspension between allocation, binding installation, and creation admission. The
        // existing submission cancellation is already installed and follows this first binding.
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
        do {
            let maxPublicationAttempts = 4
            var currentSnapshot = snapshot
            var published = false
            for attempt in 0 ..< maxPublicationAttempts {
                try requireOrigin()
                publicationMayHaveCommitted = true
                let publication = try await authority.replaceWorkingFailClosed(
                    currentDocument, expectedWorkspaceRevision: currentSnapshot.revisions.workingRevision
                )
                if publication.errorCode == nil,
                   [.applied, .unchanged, .deduplicated].contains(publication.disposition)
                {
                    published = true
                    break
                }
                publicationMayHaveCommitted = false
                try requireOrigin()
                let isRetryableConflict = publication.disposition == .conflict
                    && publication.errorCode == .stateConflict
                let isRetryableLockTimeout = publication.disposition == .failed
                    && publication.errorCode == .lockTimedOut
                guard isRetryableConflict || isRetryableLockTimeout,
                      attempt + 1 < maxPublicationAttempts,
                      let latest = await authority.canonicalWorkspaceSnapshot(workspaceID),
                      FreshCreationCarrierPatcher.canRebase(
                          from: snapshot, to: latest, hasDraftCarrier: draftCarrier != nil
                      )
                else {
                    firstSendLog.error(
                        "Carrier publication rejected attempt=\(attempt + 1, privacy: .public) disposition=\(publication.disposition.rawValue, privacy: .public) error=\(publication.errorCode?.rawValue ?? "none", privacy: .public) diagnostic=\(publication.diagnostic ?? "none", privacy: .public)"
                    )
                    throw AgentHostWorkspaceResources.Failure.contextUnavailable
                }
                try requireOrigin()
                currentSnapshot = latest
                currentDocument = try await carrierPatcher.patch(in: latest.document)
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
                let failure = (error as? AgentHostWorkspaceResources.Failure).map { String(describing: $0) }
                    ?? String(describing: type(of: error))
                firstSendLog.error("First send refused at \(stage, privacy: .public): \(failure, privacy: .public)")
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
