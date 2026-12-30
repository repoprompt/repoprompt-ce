import CryptoKit
import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension WorkspaceManagerViewModel {
    // ─────────────────────────────────────────────────────────────
    // MARK: - State helpers

    /// ─────────────────────────────────────────────────────────────
    private func updateWorkspaceState(
        _ workspace: inout WorkspaceModel,
        with state: (
            expandedFolders: [String],
            selection: StoredSelection,
            promptText: String,
            promptIDs: [UUID]
        )
    ) {
        workspace.currentPromptText = state.promptText
        workspace.selectedMetaPromptIDs = state.promptIDs
        workspace.copyPresetId = promptViewModel.selectedCopyPresetID
        workspace.copyCustomizations = promptViewModel.workingCopyCustomizations
        workspace.chatPresetId = promptViewModel.selectedChatPresetID
        workspace.dateModified = Date()
    }

    private func workspaceCaptureMirrorsMatch(
        _ workspace: WorkspaceModel,
        promptText: String,
        promptIDs: [UUID]
    ) -> Bool {
        workspace.currentPromptText == promptText
            && workspace.selectedMetaPromptIDs == promptIDs
            && workspace.copyPresetId == promptViewModel.selectedCopyPresetID
            && workspace.copyCustomizations == promptViewModel.workingCopyCustomizations
            && workspace.chatPresetId == promptViewModel.selectedChatPresetID
    }

    @discardableResult
    func captureActiveTabSnapshotForWorkspaceIndex(
        _ index: Int, source: WorkspaceSaveSource = .pollAndSaveState, publishWorkingCapture: Bool = true
    ) -> ComposeTabState? {
        guard workspaces.indices.contains(index) else { return nil }
        var workspace = workspaces[index]
        // Live editor contents belong to the presented tab, even if a document publication
        // has just changed the manager's model. A mismatch cannot be captured into either tab.
        if let presented = promptViewModel.presentedComposeTabSelection,
           presented.workspaceID != workspace.id || presented.tabID != workspace.activeComposeTabID
        {
            return nil
        }
        let (name, _) = activeComposeTabContext()
        if let activeTabID = workspace.activeComposeTabID,
           let tabIndex = workspace.composeTabs.firstIndex(where: { $0.id == activeTabID })
        {
            guard !isSnapshotCommitSuspended(forTabID: activeTabID) else { return nil }
            #if DEBUG
                debugSelectionOwnerTraceEvent("save.capture.before", workspace: workspace)
            #endif
            let storedSelection = workspace.composeTabs[tabIndex].selection
            var snapshot = collectComposeTabSnapshot(name: name, base: workspace.composeTabs[tabIndex])
            let liveUISelection = snapshot.selection
            let canonical = selectionCoordinator?.activeSelectionSnapshot(flushPendingUI: false)
            let saveSelection = Self.selectionForSaveSnapshot(
                liveUISelection: liveUISelection,
                storedSelection: storedSelection,
                canonicalSelection: canonical?.selection,
                canonicalTabID: canonical?.tabID,
                activeTabID: activeTabID
            )
            snapshot.selection = saveSelection.selection
            let storedTab = workspace.composeTabs[tabIndex]
            // The caller still owns dirty-state persistence and interrupted-save convergence.
            // This guard only avoids publishing a capture that adds timestamps without content.
            let tabChanged = Self.composeTabSnapshotHasMeaningfulChanges(snapshot, comparedTo: storedTab, touchModified: false)
            guard tabChanged || !workspaceCaptureMirrorsMatch(workspace, promptText: snapshot.promptText, promptIDs: snapshot.selectedMetaPromptIDs)
            else { return nil }
            if !tabChanged { snapshot.lastModified = storedTab.lastModified }
            recordUnpublishedComposeTabEdit(snapshot, replacing: storedTab, workspaceID: workspace.id)
            workspace.composeTabs[tabIndex] = snapshot
            updateWorkspaceState(
                &workspace,
                with: (snapshot.expandedFolders, snapshot.selection, snapshot.promptText, snapshot.selectedMetaPromptIDs)
            )
            if workspaces[index].composeTabs[tabIndex].activeAgentSessionID == snapshot.activeAgentSessionID,
               workspaces[index].composeTabs[tabIndex].id == snapshot.id
            {
                composeTabPresentationPublication = (workspace.id, [snapshot.id])
            }
            workspaces[index] = workspace
            if publishWorkingCapture {
                publishWorkingDocumentToDomainAuthority(workspace)
                #if DEBUG
                    workspaceSaveCapturePublicationCountByWorkspaceIDForTesting[workspace.id, default: 0] += 1
                #endif
            }
            let metadata = workspaceSaveMetadata(for: workspace, source: source)
            workspaceSaveTracer.capture(
                metadata: metadata,
                url: workspaceFileURL(for: workspace),
                liveUI: liveUISelection,
                stored: storedSelection,
                canonical: canonical?.selection,
                chosenOwner: saveSelection.owner
            )
            #if DEBUG
                debugSelectionOwnerTraceEvent("save.capture.after", workspace: workspace)
            #endif
            return snapshot
        } else {
            let legacy = collectWorkspaceState()
            guard !workspaceCaptureMirrorsMatch(workspace, promptText: legacy.promptText, promptIDs: legacy.promptIDs) else { return nil }
            updateWorkspaceState(&workspace, with: legacy)
            composeTabPresentationPublication = (workspace.id, [])
            workspaces[index] = workspace
            if publishWorkingCapture {
                publishWorkingDocumentToDomainAuthority(workspace)
                #if DEBUG
                    workspaceSaveCapturePublicationCountByWorkspaceIDForTesting[workspace.id, default: 0] += 1
                #endif
            }
            return nil
        }
    }

    private func reloadComposeTabsAfterSaveCaptureIfNeeded(
        _ workspace: WorkspaceModel,
        capturedSnapshot: ComposeTabState?
    ) {
        let activeTabID = resolvePresentableComposeTabSelection(in: workspace, preserving: promptViewModel.presentedComposeTabSelection)
        if capturedSnapshot?.id == activeTabID,
           promptViewModel.activeComposeTabID == activeTabID,
           promptViewModel.currentComposeTabs.map(\.id) == workspace.composeTabs.map(\.id),
           promptViewModel.currentComposeTabs.filter({ $0.id != activeTabID })
           == workspace.composeTabs.filter({ $0.id != activeTabID })
        {
            return
        }
        guard promptViewModel.currentComposeTabs != workspace.composeTabs
            || promptViewModel.activeComposeTabID != activeTabID
        else { return }
        promptViewModel.refreshComposeTabsFromWorkspace(workspace)
        #if DEBUG
            savePathComposeTabReloadCountForTesting += 1
        #endif
    }

    func hasUnsavedWorkingPublication(workspaceID: UUID) -> Bool {
        workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
            != savedWorkingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
    }

    /// True when this window published working state that no completed save is known to cover:
    /// either a capture whose save never finished, or an own working commit newer than the last
    /// saved revision this window has observed. Local state versions alone cannot see either.
    func needsOwnWorkingPublicationResolution(workspaceID: UUID) -> Bool {
        if hasUnsavedWorkingPublication(workspaceID: workspaceID) {
            return true
        }
        guard let own = ownWorkingCommitProvenanceByWorkspaceID[workspaceID] else { return false }
        guard let baseline = domainWorkspaceRevisionsByID[workspaceID] else { return true }
        return own.workingRevision > baseline.savedRevision
    }

    func markWorkingPublicationSaved(workspaceID: UUID, generation: UInt64) {
        let current = savedWorkingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        if generation > current {
            savedWorkingPublicationGenerationByWorkspaceID[workspaceID] = generation
        }
    }

    /// Revisions only move forward, so once canonical dirty state is not exactly this window's last
    /// commit it can never become this window's to save again. A later own commit re-records it.
    func forgetSupersededOwnWorkingPublication(workspaceID: UUID) {
        let current = workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        markWorkingPublicationSaved(workspaceID: workspaceID, generation: current)
        ownWorkingCommitProvenanceByWorkspaceID.removeValue(forKey: workspaceID)
    }

    /// Recovery replaced the local model with (or verified it against) clean saved canonical
    /// state, which supersedes every earlier capture of this window.
    func markLocalModelMatchesSavedCanonical(workspaceID: UUID) {
        let current = workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        markWorkingPublicationSaved(workspaceID: workspaceID, generation: current)
    }

    func forgetWorkingPublicationTracking(workspaceID: UUID) {
        workingPublicationGenerationByWorkspaceID.removeValue(forKey: workspaceID)
        savedWorkingPublicationGenerationByWorkspaceID.removeValue(forKey: workspaceID)
        ownWorkingCommitProvenanceByWorkspaceID.removeValue(forKey: workspaceID)
    }

    /// Records the canonical working state this presentation's own successful working commit
    /// produced. Revisions only move forward, so an older outcome never replaces newer evidence.
    func recordOwnWorkingCommit(
        _ outcome: DomainCommandOutcome,
        workspaceID: UUID,
        publicationGeneration: UInt64?
    ) {
        guard Self.isSuccessfulDomainOutcome(outcome),
              let revisions = outcome.workspace?.revisions ?? outcome.after,
              let digest = outcome.workspace?.document.contentDigest ?? outcome.resultingDigest
        else { return }
        if let existing = ownWorkingCommitProvenanceByWorkspaceID[workspaceID],
           existing.workingRevision > revisions.workingRevision
        {
            return
        }
        ownWorkingCommitProvenanceByWorkspaceID[workspaceID] = OwnWorkingCommitProvenance(
            workingRevision: revisions.workingRevision,
            contentDigest: digest,
            publicationGeneration: publicationGeneration
        )
    }

    /// Dirty canonical state is this window's to save only when it is exactly the revision and
    /// bytes this window last committed. There is no weaker fallback: foreign or unprovable dirty
    /// state (another window, an earlier app session) stays fail-closed. State written only by
    /// agent tools is proven by the authority instead; see `saveAgentToolWorkingState`.
    func ownedCanonicalWorkingProvenance(
        _ snapshot: DomainWorkspaceSnapshot,
        workspaceID: UUID
    ) -> OwnWorkingCommitProvenance? {
        guard snapshot.revisions.dirtyRevision != nil,
              let own = ownWorkingCommitProvenanceByWorkspaceID[workspaceID],
              own.workingRevision == snapshot.revisions.workingRevision,
              own.contentDigest == snapshot.document.contentDigest
        else { return nil }
        return own
    }

    enum OwnedWorkingConvergenceResult {
        case converged
        case failed(WorkspacePersistenceFailureCategory)
    }

    /// Single bounded attempt to finish this window's interrupted save. It submits no new bytes:
    /// the authority persists its current working document only while it is still the proven
    /// revision (fail-closed CAS), so a concurrent writer yields a conflict, never a clobber.
    func convergeOwnedWorkingPublication(
        workspaceID: UUID,
        provenance: OwnWorkingCommitProvenance,
        fileURL: URL,
        source: WorkspaceSaveSource
    ) async -> OwnedWorkingConvergenceResult {
        guard let domainWorkspaceAuthorityClient,
              !agentAdmissionRecoveryOwnsWorkspace(workspaceID)
        else { return .failed(.durabilityUncertain) }
        #if DEBUG
            await ownedWorkingConvergenceWillSaveHandlerForTesting?(workspaceID)
        #endif
        let outcome = await domainWorkspaceAuthorityClient.saveCommittedWorkingRevision(
            workspaceID: workspaceID,
            expectedWorkspaceRevision: provenance.workingRevision
        )
        let revisions = outcome.workspace?.revisions ?? outcome.after
        guard Self.isSuccessfulDomainOutcome(outcome), revisions?.dirtyRevision == nil else {
            // A conflict outcome describes a peer's newer revision. This window's model has not
            // adopted it, so it must not become this window's CAS baseline either.
            let category = WorkspacePersistenceFailureCategory.classify(domainErrorCode: outcome.errorCode)
            recordOwnedWorkingConvergence(
                "failed",
                workspaceID: workspaceID,
                source: source,
                category: category
            )
            return .failed(category)
        }
        applyDomainAuthorityOutcome(outcome, workspaceID: workspaceID)
        WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
        if let generation = provenance.publicationGeneration {
            markWorkingPublicationSaved(workspaceID: workspaceID, generation: generation)
        }
        recordOwnedWorkingConvergence("converged", workspaceID: workspaceID, source: source)
        return .converged
    }

    enum AgentToolWorkingSaveResult {
        case saved(revision: UInt64)
        case failed(WorkspacePersistenceFailureCategory, revision: UInt64)
        /// Clean, or dirty with a change that agent tools did not make.
        case notApplicable
    }

    /// Agent hosts commit tool effects, such as a read added to a tab's selection, that no window
    /// owns or saves. Nothing else will ever save them, so finish that save here. The authority
    /// proves the origin of every unsaved change and the save is pinned to that revision.
    func saveAgentToolWorkingState(
        workspaceID: UUID,
        source: WorkspaceSaveSource
    ) async -> AgentToolWorkingSaveResult {
        guard let domainWorkspaceAuthorityClient,
              !agentAdmissionRecoveryOwnsWorkspace(workspaceID),
              let (revision, outcome) = await domainWorkspaceAuthorityClient.saveAgentToolWorkingRevision(workspaceID: workspaceID)
        else { return .notApplicable }
        guard Self.isSuccessfulDomainOutcome(outcome) else {
            let category: WorkspacePersistenceFailureCategory = switch (outcome.errorCode, outcome.diagnostic) {
            case (.stateConflict, "external_document_changed_during_save"): .authorityExternalConflict
            case (.stateConflict, "catalog_revision_mismatch"): .workspaceChanged
            default: .classify(domainErrorCode: outcome.errorCode)
            }
            recordOwnedWorkingConvergence("agentToolFailed", workspaceID: workspaceID, source: source, category: category)
            return .failed(category, revision: revision)
        }
        // This window may not have adopted the tool's document yet. Its CAS baseline must keep
        // coming from the authority's publication, or its next save could overwrite these bytes.
        if let fileURL = outcome.workspace?.document.fileURL ?? workspace(withID: workspaceID).map({ workspaceFileURL(for: $0) }) {
            WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
        }
        recordOwnedWorkingConvergence("agentToolSaved", workspaceID: workspaceID, source: source)
        return .saved(revision: revision)
    }

    enum UnsavedWorkingPublicationResolution {
        case converged
        case convergenceFailed(WorkspacePersistenceFailureCategory)
        case notOwned
        case canonicalClean
        case unavailable
    }

    /// Resolves an own publication whose save never completed while the local state version
    /// already looks saved. Reads canonical state without recording admission transitions.
    func resolveUnsavedWorkingPublication(
        workspaceID: UUID,
        source: WorkspaceSaveSource
    ) async -> UnsavedWorkingPublicationResolution {
        guard let domainWorkspaceAuthorityClient,
              let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceID),
              snapshot.health.acceptsMutations
        else { return .unavailable }
        guard snapshot.revisions.dirtyRevision != nil else {
            if let own = ownWorkingCommitProvenanceByWorkspaceID[workspaceID],
               own.workingRevision <= snapshot.revisions.savedRevision
            {
                // A completed save (possibly a peer's) already covers this window's last commit.
                ownWorkingCommitProvenanceByWorkspaceID.removeValue(forKey: workspaceID)
            }
            return .canonicalClean
        }
        guard let provenance = ownedCanonicalWorkingProvenance(snapshot, workspaceID: workspaceID) else {
            // Another writer superseded this window's publication. It is not ours to persist;
            // stop re-reading the authority for it on every poll.
            forgetSupersededOwnWorkingPublication(workspaceID: workspaceID)
            recordOwnedWorkingConvergence("notOwned", workspaceID: workspaceID, source: source)
            return .notOwned
        }
        switch await convergeOwnedWorkingPublication(
            workspaceID: workspaceID,
            provenance: provenance,
            fileURL: snapshot.document.fileURL,
            source: source
        ) {
        case .converged:
            return .converged
        case let .failed(category):
            return .convergenceFailed(category)
        }
    }

    /// Lifecycle callers must distinguish an unowned change from a failed save of a
    /// tool-owned change. The latter is still dirty and cannot authorize closing.
    private func agentToolWorkingSaveOutcome(
        workspaceID: UUID,
        stateVersion: Int,
        source: WorkspaceSaveSource
    ) async -> WorkspacePersistenceOutcome {
        switch await saveAgentToolWorkingState(workspaceID: workspaceID, source: source) {
        case .saved: .persisted(workspaceID: workspaceID, stateVersion: stateVersion)
        case .notApplicable: .notRequired(workspaceID: workspaceID)
        case let .failed(category, _): .rejected(reason: "agent_tool_save_failed", category: category)
        }
    }

    func recordOwnedWorkingConvergence(
        _ result: String,
        workspaceID: UUID,
        source: WorkspaceSaveSource,
        category: WorkspacePersistenceFailureCategory? = nil
    ) {
        var fields = [
            "event=workspaceSave.ownedWorkingConvergence.\(result)",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))",
            "source=\(Self.sanitizedAdmissionDiagnostic(source.description))"
        ]
        if let category {
            fields.append("category=\(Self.sanitizedAdmissionDiagnostic(category.rawValue))")
        }
        Self.agentAdmissionLogger.notice("\(fields.joined(separator: " "), privacy: .public)")
    }

    static func sanitizedAdmissionDiagnostic(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let scalars = raw.unicodeScalars.prefix(64).map {
            allowed.contains($0) ? Character(String($0)) : "_"
        }
        return String(scalars)
    }

    func pollAndSaveState(source: WorkspaceSaveSource = .pollAndSaveState) {
        guard let captured = captureActiveWorkspaceForSave(source: source) else { return }
        scheduleSave(
            workspaceID: captured.workspaceID, fileURL: captured.fileURL, source: source,
            recaptureActivationGeneration: captured.activationGeneration
        )
    }

    /// Capture/publication is shared; the caller chooses its existing persistence owner.
    func captureActiveWorkspaceForSave(
        source: WorkspaceSaveSource,
        requiringReadyForeground: Bool = false
    ) -> (workspaceID: UUID, fileURL: URL, activationGeneration: UInt64)? {
        guard let active = activeWorkspace else { return nil }
        let workspaceID = active.id
        let activationGeneration = rootActivationGeneration

        // Post notification to allow SwiftUI views to flush pending state
        NotificationCenter.default.post(
            name: .workspaceWillSave,
            object: nil,
            userInfo: [
                "windowID": promptViewModel.windowID,
                "workspaceID": workspaceID
            ]
        )

        // 1) Call all "beforeSave" listeners, passing the active workspace
        if let active = activeWorkspace {
            for listenerRecord in beforeSaveListeners {
                listenerRecord.listener(active)
            }
        }

        guard activeWorkspaceID == workspaceID, rootActivationGeneration == activationGeneration,
              let index = workspaceIndex(for: workspaceID)
        else { return nil }
        if requiringReadyForeground {
            let tabID = workspaces[index].activeComposeTabID ?? workspaces[index].composeTabs.first?.id
            guard tabID == promptViewModel.activeComposeTabID,
                  tabID.map({ !isSnapshotCommitSuspended(forTabID: $0) }) ?? true
            else { return nil }
        }
        let snapshot = captureActiveTabSnapshotForWorkspaceIndex(index, source: source)
        guard let capturedWorkspace = workspace(withID: workspaceID) else { return nil }
        let fileURL = workspaceFileURL(for: capturedWorkspace)
        reloadComposeTabsAfterSaveCaptureIfNeeded(capturedWorkspace, capturedSnapshot: snapshot)
        if let snapshot {
            composeTabSnapshotSubject.send(snapshot)
        }
        return (workspaceID, fileURL, activationGeneration)
    }

    /// A dirty notification can precede the deferred publication of that same live UI edit.
    /// Recapture only for the active save owner; direct and inactive saves keep their model input.
    func recaptureWorkspaceForSaveRetry(
        workspaceID: UUID,
        activationGeneration: UInt64?,
        fileURL: URL,
        source: WorkspaceSaveSource
    ) throws -> UInt64? {
        guard let activationGeneration,
              activeWorkspaceID == workspaceID, rootActivationGeneration == activationGeneration,
              !isSwitchingWorkspace, !isPreparingForWindowClose
        else { return nil }
        guard let captured = captureActiveWorkspaceForSave(source: source, requiringReadyForeground: true),
              captured.workspaceID == workspaceID, captured.activationGeneration == activationGeneration,
              captured.fileURL == fileURL
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        return workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
    }

    func pollAndSaveStateAsync(
        source: WorkspaceSaveSource = .pollAndSaveStateAsync
    ) async {
        _ = await pollAndSaveStateWithOutcomeAsync(source: source)
    }

    /// Join the regular workspace save owner, then verify the exact binding even
    /// if a pin or selection edit superseded the document.
    func persistAgentCarrier(_ binding: AgentPersistentSessionBindingIdentity) async -> Bool {
        guard let workspaceID = binding.workspaceID, activeWorkspaceID == workspaceID,
              activeAgentSessionID(forTabID: binding.tabID, inWorkspaceID: workspaceID) == binding.sessionID
        else { return false }
        _ = await pollAndSaveStateWithOutcomeAsync(
            workspaceID: workspaceID, source: .agentSessionLifecycleAdmission, publishWorkingCapture: false
        )
        guard let stored = await durableWorkspaceForMutationReadback(workspaceID: workspaceID),
              !stored.composeTabsDecodeWasLossy, stored.consolidatedIntoWorkspaceID == nil,
              activeWorkspaceID == workspaceID,
              activeAgentSessionID(forTabID: binding.tabID, inWorkspaceID: workspaceID) == binding.sessionID
        else { return false }
        let matches = stored.composeTabs.filter { $0.id == binding.tabID || $0.activeAgentSessionID == binding.sessionID }
        return matches.count == 1 && matches.first?.id == binding.tabID && matches.first?.activeAgentSessionID == binding.sessionID
            && !stored.stashedTabs.contains { $0.tab.id == binding.tabID || $0.tab.activeAgentSessionID == binding.sessionID }
    }

    /// A point read of durable bytes, independent of local save-version bookkeeping. Canonical
    /// working state is journaled and survives restart even when the saved file is still older.
    /// This read never publishes a projection or advances this manager's authority baseline.
    func durableWorkspaceForMutationReadback(workspaceID: UUID) async -> WorkspaceModel? {
        guard !Task.isCancelled, !isPreparingForWindowClose,
              let local = workspace(withID: workspaceID), !local.isEphemeral
        else { return nil }
        let fileURL = workspaceFileURL(for: local)
        let persisted: WorkspaceModel?
        if let domainWorkspaceAuthorityClient {
            guard let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceID),
                  snapshot.health.acceptsMutations,
                  snapshot.document.workspaceID == workspaceID,
                  snapshot.document.fileURL == fileURL
            else { return nil }
            persisted = try? await WorkspaceFileDecodeCache.shared.documentPreparation.projection(
                from: snapshot.document
            )
        } else {
            persisted = await Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: fileURL) else { return nil as WorkspaceModel? }
                return try? Self.decodeDomainWorkspaceProjection(documentBytes: data, fileURL: fileURL)
            }.value
        }
        guard !Task.isCancelled, !isPreparingForWindowClose,
              let current = workspace(withID: workspaceID), !current.isEphemeral,
              workspaceFileURL(for: current) == fileURL,
              persisted?.id == workspaceID
        else { return nil }
        return persisted
    }

    /// `allowRetainedAgentAdmissionRecoveryRetry` is false at leased admission save call sites:
    /// a retained recovery retry acquires the same workspace lease and must run after release.
    func pollAndSaveStateWithOutcomeAsync(
        workspaceID requestedWorkspaceID: UUID? = nil,
        source: WorkspaceSaveSource = .pollAndSaveStateAsync,
        allowRetainedAgentAdmissionRecoveryRetry: Bool = true,
        publishWorkingCapture: Bool = true,
        requiringAgentAdmission: AgentProvisionalAdmissionIdentity? = nil
    ) async -> WorkspacePersistenceOutcome {
        guard !Task.isCancelled else {
            return .rejected(reason: "own_save_cancelled", category: .cancelled)
        }
        guard let workspaceID = requestedWorkspaceID ?? activeWorkspace?.id,
              let initialWorkspace = workspace(withID: workspaceID)
        else { return .rejected(reason: "active_workspace_unavailable") }
        guard !initialWorkspace.isEphemeral else { return .notRequired(workspaceID: workspaceID) }
        let globalFenceAtEntry = ownSaveFenceGeneration
        // Recovery drains tracked saves itself. Finish any permitted retained retry before
        // registering this caller's completion, or it would wait on its own save admission.
        if allowRetainedAgentAdmissionRecoveryRetry,
           agentAdmissionRecoveryOwnsWorkspace(workspaceID)
        {
            _ = await domainAuthorityAdmissionIssue(for: workspaceID)
        }
        guard !Task.isCancelled else {
            return .rejected(reason: "own_save_cancelled", category: .cancelled)
        }
        guard workspace(withID: workspaceID) != nil else {
            return .rejected(reason: "active_workspace_unavailable")
        }
        guard ownSaveFenceGeneration == globalFenceAtEntry else {
            return .rejected(reason: "own_save_superseded", category: .cancelled)
        }
        let fence = currentOwnSaveFence(workspaceID: workspaceID)
        let predecessors = ownTrackedSaveTasks(workspaceID: workspaceID)
        let taskID = UUID()
        let completion = OwnSaveWaitGate()
        let trackedCompletion = Task<Void, Never> { @MainActor in
            _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                completion.install(continuation)
            }
        }
        // Keep execution in the caller's task (including its cancellation semantics), while
        // exposing its complete lifetime to subsequent saves, admission, recovery and close.
        scheduledWorkspaceSaveTasks[workspaceID, default: [:]][taskID] = trackedCompletion
        defer {
            completion.resume(with: .success(()))
            scheduledWorkspaceSaveTasks[workspaceID]?.removeValue(forKey: taskID)
            if scheduledWorkspaceSaveTasks[workspaceID]?.isEmpty == true {
                scheduledWorkspaceSaveTasks.removeValue(forKey: workspaceID)
            }
        }
        #if DEBUG
            ownSaveDidRegisterHandlerForTesting?(workspaceID, predecessors.count)
        #endif
        do {
            for predecessor in predecessors {
                try await Self.awaitOwnSaveCompletion(predecessor)
            }
            try Task.checkCancellation()
            return await pollAndSaveStateWithOutcomeAsync(
                workspaceID: workspaceID,
                source: source,
                allowRetainedAgentAdmissionRecoveryRetry: false,
                ownSaveFence: fence,
                publishWorkingCapture: publishWorkingCapture,
                requiringAgentAdmission: requiringAgentAdmission
            )
        } catch {
            return .rejected(reason: "own_save_cancelled", category: .cancelled)
        }
    }

    func pollAndSaveStateWithOutcomeAsync(
        workspaceID requestedWorkspaceID: UUID? = nil,
        source: WorkspaceSaveSource,
        allowRetainedAgentAdmissionRecoveryRetry: Bool,
        ownSaveFence: OwnSaveFence?,
        publishWorkingCapture: Bool = true,
        requiringAgentAdmission: AgentProvisionalAdmissionIdentity? = nil
    ) async -> WorkspacePersistenceOutcome {
        guard let wsID = requestedWorkspaceID ?? activeWorkspace?.id,
              let currentWorkspace = workspace(withID: wsID)
        else {
            return .rejected(reason: "active_workspace_unavailable")
        }
        guard isOwnSaveFenceCurrent(ownSaveFence, workspaceID: wsID) else {
            return .rejected(reason: "own_save_superseded", category: .cancelled)
        }
        guard !currentWorkspace.isEphemeral else { return .notRequired(workspaceID: wsID) }
        if allowRetainedAgentAdmissionRecoveryRetry,
           agentAdmissionRecoveryOwnsWorkspace(wsID)
        {
            _ = await domainAuthorityAdmissionIssue(for: wsID)
        }
        guard !agentAdmissionRecoveryOwnsWorkspace(wsID) else {
            return .rejected(
                reason: "agent_admission_recovery_pending",
                category: .durabilityUncertain
            )
        }
        func includesRequiredAdmission(_ workspace: WorkspaceModel) -> Bool {
            guard let requiringAgentAdmission else { return true }
            return WorkspaceAgentAdmissionDocument.recoveryProjection(in: workspace, identity: requiringAgentAdmission).containsIdentity
        }
        // Joining a predecessor may let a peer document displace an unpublished lane before
        // this save captures anything. Return to the initiating admission without writing.
        guard includesRequiredAdmission(currentWorkspace) else {
            return .rejected(reason: "provisional_admission_capture_changed", category: .workspaceChanged)
        }
        let cur = stateVersionByWorkspaceID[wsID, default: 0]
        let last = lastSavedVersionByWorkspaceID[wsID, default: -1]

        if cur == last {
            // The local state version looks saved, but a save capture publishes working state
            // without bumping it. If that save was interrupted, canonical stays dirty with no live
            // save (#1089): finish it only when the dirty bytes are provably this window's own.
            guard needsOwnWorkingPublicationResolution(workspaceID: wsID) else {
                return await agentToolWorkingSaveOutcome(workspaceID: wsID, stateVersion: cur, source: source)
            }
            switch await resolveUnsavedWorkingPublication(workspaceID: wsID, source: source) {
            case .converged:
                return .persisted(workspaceID: wsID, stateVersion: cur)
            case let .convergenceFailed(category):
                recordAgentAdmissionSaveFailure(
                    WorkspacePersistenceFailure(category: category, authorityStarted: true),
                    workspaceID: wsID,
                    source: source
                )
                return .rejected(reason: "owned_working_convergence_failed", category: category)
            case .notOwned:
                // Foreign dirty state stays fail-closed; this window has nothing newer to save.
                return await agentToolWorkingSaveOutcome(workspaceID: wsID, stateVersion: cur, source: source)
            case .canonicalClean, .unavailable:
                // A capture that never reached canonical state is saved by the ordinary path below,
                // which re-captures it and reports any owning persistence failure.
                guard hasUnsavedWorkingPublication(workspaceID: wsID) else {
                    return .notRequired(workspaceID: wsID)
                }
            }
        }

        let recaptureActivationGeneration = activeWorkspaceID == wsID && !isSwitchingWorkspace
            ? rootActivationGeneration : nil

        // Post notification to allow SwiftUI views to flush pending state
        NotificationCenter.default.post(
            name: .workspaceWillSave,
            object: nil,
            userInfo: [
                "windowID": promptViewModel.windowID,
                "workspaceID": wsID
            ]
        )

        // Call before-save listeners for the workspace this admission is saving.
        if let targetWorkspace = workspace(withID: wsID) {
            for listenerRecord in beforeSaveListeners {
                listenerRecord.listener(targetWorkspace)
            }
        }

        guard let index = workspaceIndex(for: wsID) else {
            return .rejected(reason: "workspace_changed_before_capture")
        }
        // A provisional Agent identity belongs to its leased durable save. Publishing
        // this capture separately can resurrect it after that save refuses and rolls back.
        // A later tab selection must not release this exact editor while its capture is writing.
        let presentationID = UUID()
        if let selected = promptViewModel.presentedComposeTabSelection,
           selected.workspaceID == wsID, selected.tabID == workspaces[index].activeComposeTabID
        {
            inFlightComposeTabPresentations[presentationID] = .init(workspaceID: wsID, tabID: selected.tabID)
        }
        defer { inFlightComposeTabPresentations.removeValue(forKey: presentationID) }
        let snapshot = captureActiveTabSnapshotForWorkspaceIndex(
            index, source: source, publishWorkingCapture: publishWorkingCapture
        )
        guard let capturedWorkspace = workspace(withID: wsID) else {
            return .rejected(reason: "workspace_changed_after_capture")
        }
        guard includesRequiredAdmission(capturedWorkspace) else {
            return .rejected(reason: "provisional_admission_capture_changed", category: .workspaceChanged)
        }
        let fileURL = workspaceFileURL(for: capturedWorkspace)
        reloadComposeTabsAfterSaveCaptureIfNeeded(capturedWorkspace, capturedSnapshot: snapshot)
        if let snapshot {
            composeTabSnapshotSubject.send(snapshot)
        }
        #if DEBUG
            if let workspacePersistenceOutcomeOverrideForTesting {
                return workspacePersistenceOutcomeOverrideForTesting
            }
        #endif
        let saveResult = await saveWorkspaceAsync(
            workspaceID: wsID,
            fileURL: fileURL,
            source: source,
            ownSaveFence: ownSaveFence,
            recaptureActivationGeneration: recaptureActivationGeneration
        )
        let savedStateVersion: Int
        switch saveResult {
        case let .success(version):
            savedStateVersion = version
        case let .failure(failure):
            if workspace(withID: wsID)?.isEphemeral == true {
                return .notRequired(workspaceID: wsID)
            }
            recordAgentAdmissionSaveFailure(
                failure,
                workspaceID: wsID,
                source: source
            )
            return .rejected(
                reason: failure.publicReason,
                category: failure.category,
                domainDiagnostic: failure.domainDiagnostic,
                domainErrorCode: failure.domainErrorCode,
                workingCommitted: failure.acceptedOutcomeApplied
            )
        }
        await workspaceDiskWriter.flush(url: fileURL)
        guard workspace(withID: wsID) != nil else {
            return .rejected(reason: "workspace_changed_after_save")
        }
        lastSavedVersionByWorkspaceID[wsID] = max(
            lastSavedVersionByWorkspaceID[wsID, default: -1],
            savedStateVersion
        )
        recordAgentAdmissionSaveSuccess(
            workspaceID: wsID,
            stateVersion: savedStateVersion,
            source: source
        )
        return .persisted(workspaceID: wsID, stateVersion: savedStateVersion)
    }

    func restoreWorkspaceState(
        _ workspace: WorkspaceModel,
        refreshExistingRootFolderState: Bool = true
    ) async {
        let wsID = workspace.id
        #if DEBUG
            let restoreStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        // If another workspace is active, don't apply UI state for this one.
        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "inactiveWorkspace",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard let index = workspaceIndex(for: wsID) else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "missingWorkspaceIndex",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // Work off a local copy so we don't rely on `index` after awaits.
        var upgraded = workspaces[index]
        #if DEBUG
            let normalizationStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let composeTabsBeforeNormalization = upgraded.composeTabs.count
        #endif
        upgraded.normalizeComposeTabInvariants()
        if !canPresentComposeTab(workspaceID: wsID, tabID: upgraded.activeComposeTabID) {
            upgraded.activeComposeTabID = resolvePresentableComposeTabSelection(
                in: upgraded, preserving: promptViewModel.presentedComposeTabSelection
            )
        }
        workspaces[index] = upgraded
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.normalization",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "composeTabsBefore": "\(composeTabsBeforeNormalization)",
                    "composeTabsAfter": "\(upgraded.composeTabs.count)",
                    "composeTabsNormalized": "\(upgraded.normalizationRequiresSave)",
                    "activeComposeTabID": restorePerfRecorder.shortID(upgraded.activeComposeTabID),
                    "duration": normalizationStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        #if DEBUG
            let loadComposeTabsStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        promptViewModel.loadComposeTabsFromWorkspace(upgraded)
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.loadComposeTabs",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "composeTabs": "\(upgraded.composeTabs.count)",
                    "stashedTabs": "\(upgraded.stashedTabs.count)",
                    "activeComposeTabID": restorePerfRecorder.shortID(upgraded.activeComposeTabID),
                    "duration": loadComposeTabsStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        guard let activeID = upgraded.activeComposeTabID,
              let activeTab = upgraded.composeTabs.first(where: { $0.id == activeID }) ?? upgraded.composeTabs.first
        else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "missingActiveTab",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        promptViewModel.tokenCountingViewModel.suspendAutomaticRecounts()
        defer {
            promptViewModel.tokenCountingViewModel.resumeAutomaticRecounts()
        }

        #if DEBUG
            let applyComposeTabStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        #if DEBUG
            debugSelectionOwnerTraceEvent("restore.applyComposeTab.before", workspace: upgraded)
        #endif
        await fileManager.withDeferredSelectionSliceSnapshotRebuild(reason: "workspaceRestore.applyComposeTab") {
            await applyComposeTabStateInternal(
                tabID: activeTab.id,
                markWorkspaceDirtyAfterApply: false,
                performFinalRecount: false
            )
        }
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.applyComposeTab",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "tabID": restorePerfRecorder.shortID(activeTab.id),
                    "selectedPaths": "\(activeTab.selection.selectedPaths.count)",
                    "sliceFiles": "\(activeTab.selection.slices.count)",
                    "expandedFolders": "\(activeTab.expandedFolders.count)",
                    "selectedPromptIDs": "\(activeTab.selectedMetaPromptIDs.count)",
                    "duration": applyComposeTabStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        let latestAppliedTab = composeTab(with: activeID) ?? activeTab
        #if DEBUG
            debugSelectionOwnerTraceEvent("restore.applyComposeTab.after", workspace: activeWorkspace)
        #endif

        // Workspace may have been deleted/reordered while we were awaiting.
        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "switchedDuringApply",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard let idx2 = workspaceIndex(for: wsID) else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "deletedDuringApply",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        #if DEBUG
            let legacyMirrorStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        workspaces[idx2].currentPromptText = latestAppliedTab.promptText
        workspaces[idx2].selectedMetaPromptIDs = latestAppliedTab.selectedMetaPromptIDs
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.legacyWorkspaceMirror",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "tabID": restorePerfRecorder.shortID(latestAppliedTab.id),
                    "selectedPaths": "\(latestAppliedTab.selection.selectedPaths.count)",
                    "expandedFolders": "\(latestAppliedTab.expandedFolders.count)",
                    "duration": legacyMirrorStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // Yield after prompt updates
        await Task.yield()

        // Workspace might have been deleted/switched during yield.
        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "switchedDuringYield",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard let idx2 = workspaceIndex(for: wsID) else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "deletedDuringYield",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // 3️⃣.5 Restore preset selections and customizations (with safe fallbacks for migration)
        // IMPORTANT: Set workspace ID on fileManager BEFORE selectCopyPreset so GlobalSettings uses correct workspace
        #if DEBUG
            let copyPresetStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        fileManager.setCurrentWorkspaceID(wsID)

        if let savedCopyPreset = workspace.copyPresetId {
            promptViewModel.selectCopyPreset(savedCopyPreset)
        } else {
            promptViewModel.selectCopyPreset(BuiltInCopyPresets.standard.id)
        }

        let activeCopyPreset = promptViewModel.currentCopyPreset()
        let storedWorkspaceCustomizations = workspaces[idx2].copyCustomizations
        if activeCopyPreset.builtInKind == .manual {
            let sanitizedWorkspaceCustomizations = storedWorkspaceCustomizations?
                .removingCodeMapUsageOverride()
            let persistedWorkspaceCustomizations = sanitizedWorkspaceCustomizations?.hasCustomizations == true
                ? sanitizedWorkspaceCustomizations
                : nil
            promptViewModel.workingCopyCustomizations = persistedWorkspaceCustomizations ?? .init()
            if workspaces[idx2].copyCustomizations != persistedWorkspaceCustomizations {
                workspaces[idx2].copyCustomizations = persistedWorkspaceCustomizations
                markWorkspaceDirty()
            }
        } else {
            promptViewModel.workingCopyCustomizations = storedWorkspaceCustomizations ?? .init()
        }
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.copyPreset",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "savedCopyPreset": workspace.copyPresetId?.uuidString ?? "nil",
                    "activeCopyPreset": activeCopyPreset.id.uuidString,
                    "manualPreset": "\(activeCopyPreset.builtInKind == .manual)",
                    "customizationsDirty": "\(workspaces[idx2].copyCustomizations != storedWorkspaceCustomizations)",
                    "duration": copyPresetStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        let restoredChatPresetID = workspace.chatPresetId ?? ChatPreset.BuiltIn.chat.id
        #if DEBUG
            let chatPresetStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        promptViewModel.selectChatPreset(restoredChatPresetID)
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.chatPreset",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "chatPresetID": restoredChatPresetID.uuidString,
                    "duration": chatPresetStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // Yield after prompt updates
        await Task.yield()

        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "switchedDuringPresetYield",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard workspaceIndex(for: wsID) != nil else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "deletedDuringPresetYield",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        // 4️⃣ Ensure folder checkbox state is consistent for roots that remain loaded.
        // Workspace switches that are about to unload the outgoing roots defer this
        // reconciliation until the target workspace has hydrated.
        #if DEBUG
            let refreshRootFolderStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        if refreshExistingRootFolderState {
            fileManager.refreshRootFolderState()
        }
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.refreshRootFolderState",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "rootCount": "\(fileManager.rootFolders.count)",
                    "skipped": "\(!refreshExistingRootFolderState)",
                    "duration": refreshRootFolderStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        // 5️⃣ Update dirty-preset indicator
        #if DEBUG
            let activePresetDirtyCheckStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        checkIfActivePresetIsDirty(with: fileManager.selectedFiles)
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.activePresetDirtyCheck",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "selectedFiles": "\(fileManager.selectedFiles.count)",
                    "duration": activePresetDirtyCheckStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        #if DEBUG
            let settingsSyncStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        promptViewModel.syncSettingsFromSettingsManager()
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.settingsSync",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(wsID),
                    "duration": settingsSyncStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif

        if let active = activeWorkspaceID, active != wsID {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "switchedBeforeTokenRecount",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        guard workspaceIndex(for: wsID) != nil else {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.restoreState.abort",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(wsID),
                        "reason": "deletedBeforeTokenRecount",
                        "durationSinceRestoreStart": restoreStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }

        #if DEBUG
            let tokenRecountStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let tokenRecountWatchdogID = UUID()
            let tokenRecountTabID = latestAppliedTab.id
            let tokenRecountSelection = latestAppliedTab.selection
            let tokenRecountSelectedPaths = tokenRecountSelection.selectedPaths.count
            let tokenRecountSliceFiles = tokenRecountSelection.slices.count
            let tokenRecountSelectionFields = WorkspaceSelectionDebugSignature.unprefixedFields(for: tokenRecountSelection)
            debugSelectionOwnerTraceEvent("restore.tokenRecount.begin", workspace: activeWorkspace)
            restoreTokenRecountWatchdogIDs.insert(tokenRecountWatchdogID)
            var tokenRecountBeginFields = tokenRecountSelectionFields
            tokenRecountBeginFields["workspaceID"] = restorePerfRecorder.shortID(wsID)
            tokenRecountBeginFields["tabID"] = restorePerfRecorder.shortID(tokenRecountTabID)
            tokenRecountBeginFields["rootCount"] = "\(fileManager.rootFolders.count)"
            tokenRecountBeginFields["selectedFiles"] = "\(fileManager.selectedFiles.count)"
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.tokenRecount.begin",
                fields: tokenRecountBeginFields
            )
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self,
                      restoreTokenRecountWatchdogIDs.contains(tokenRecountWatchdogID)
                else { return }
                var fields = promptViewModel.tokenCountingViewModel.debugTokenRecountStateFields()
                fields["workspaceID"] = restorePerfRecorder.shortID(wsID)
                fields["tabID"] = restorePerfRecorder.shortID(tokenRecountTabID)
                fields["duration"] = tokenRecountStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                fields["rootCount"] = "\(fileManager.rootFolders.count)"
                fields["selectedFiles"] = "\(fileManager.selectedFiles.count)"
                fields["tabSelectedPaths"] = "\(tokenRecountSelectedPaths)"
                fields["tabSliceFiles"] = "\(tokenRecountSliceFiles)"
                for (key, value) in tokenRecountSelectionFields {
                    fields[key] = value
                }
                restorePerfRecorder.event("workspaceSwitch.restoreState.tokenRecount.watchdog", fields: fields)
            }
        #endif
        let forcedRecountSpan = StartupPhaseLog.begin(.forcedTokenRecount, window: promptViewModel.windowID)
        await promptViewModel.tokenCountingViewModel.forceImmediateRecount(windowOrdinal: promptViewModel.windowID)
        forcedRecountSpan.end()
        #if DEBUG
            restoreTokenRecountWatchdogIDs.remove(tokenRecountWatchdogID)
            var tokenRecountEndFields = tokenRecountSelectionFields
            tokenRecountEndFields["workspaceID"] = restorePerfRecorder.shortID(wsID)
            tokenRecountEndFields["duration"] = tokenRecountStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
            restorePerfRecorder.event(
                "workspaceSwitch.restoreState.tokenRecount",
                fields: tokenRecountEndFields
            )
        #endif
    }

    @MainActor
    private static var nextWorkspaceSelectionRevision: UInt64 = 1
    @MainActor
    private static var nextMCPSelectionPropagationRevision: UInt64 = 1

    func refreshSelectionMirrorContextRevision() {
        let context: SelectionMirrorContext? = if let activeWorkspaceID,
                                                  let workspace = workspaces.first(where: { $0.id == activeWorkspaceID }),
                                                  let tabID = workspace.activeComposeTabID ?? workspace.composeTabs.first?.id
        {
            SelectionMirrorContext(workspaceID: activeWorkspaceID, tabID: tabID)
        } else {
            nil
        }
        guard context != lastSelectionMirrorContext else { return }
        lastSelectionMirrorContext = context
        incrementSelectionMirrorContextRevision()
    }

    func bumpStateVersion(for id: UUID?, source: StaticString = #function) {
        guard let id else { return }
        stateVersionByWorkspaceID[id, default: 0] &+= 1 // wraparound-safe
        #if DEBUG
            lastStateVersionWriterForTesting[id] = String(describing: source)
        #endif
    }

    func markWorkspaceDirty(workspaceID: UUID) {
        bumpStateVersion(for: workspaceID)
    }

    func captureDeferredWorkspaceObservation<Value>(_ value: Value) -> DeferredWorkspaceObservation<Value> {
        DeferredWorkspaceObservation(
            value: value,
            workspaceID: activeWorkspaceID,
            wasSwitchingWorkspace: isSwitchingWorkspace
        )
    }

    func acceptsDeferredWorkspaceObservation(
        _ observation: DeferredWorkspaceObservation<some Any>
    ) -> Bool {
        guard let observedWorkspaceID = observation.workspaceID else { return false }
        return !observation.wasSwitchingWorkspace
            && !isSwitchingWorkspace
            && observedWorkspaceID == activeWorkspaceID
    }

    private static func allocateWorkspaceSelectionRevision() -> UInt64 {
        let revision = nextWorkspaceSelectionRevision
        nextWorkspaceSelectionRevision &+= 1
        return revision
    }

    func registerMCPSelectionSourceMutation(
        for identity: WorkspaceSelectionIdentity
    ) -> MCPSelectionPropagationRegistration {
        let revision = Self.nextMCPSelectionPropagationRevision
        Self.nextMCPSelectionPropagationRevision &+= 1

        let key = WorkspaceTabSelectionKey(workspaceID: identity.workspaceID, tabID: identity.tabID)
        latestMCPSelectionRevisionByWorkspaceTab[key] = revision

        let peerHostIDs = Set((resolvedWindowRegistry?.workspaceWindowHosts ?? []).compactMap { window -> UUID? in
            guard !window.isClosing else { return nil }
            let peer = window.workspaceManager
            guard peer !== self,
                  peer.composeTab(for: identity) != nil
            else { return nil }
            return peer.mcpSelectionPropagationHostID
        })
        return MCPSelectionPropagationRegistration(
            sourceRevision: revision,
            peerHostIDs: peerHostIDs
        )
    }

    func acceptMCPPeerSelectionRevision(_ revision: UInt64, for identity: WorkspaceSelectionIdentity) -> Bool {
        let key = WorkspaceTabSelectionKey(workspaceID: identity.workspaceID, tabID: identity.tabID)
        guard revision > latestMCPSelectionRevisionByWorkspaceTab[key, default: 0] else { return false }
        latestMCPSelectionRevisionByWorkspaceTab[key] = revision
        return true
    }

    func canCommitMCPSelectionPeerMutation(_ fence: MCPSelectionPeerMutationFence) -> Bool {
        guard fence.hostID == mcpSelectionPropagationHostID else { return false }
        return (resolvedWindowRegistry?.workspaceWindowHosts ?? []).contains { window in
            !window.isClosing && window.workspaceManager === self
        }
    }

    func selectionRevisionForMCP(workspaceID: UUID, tabID: UUID) -> UInt64 {
        selectionRevision(workspaceID: workspaceID, tabID: tabID)
    }

    func selectionRevision(workspaceID: UUID, tabID: UUID?) -> UInt64 {
        guard let tabID else { return 0 }
        return selectionRevisionByWorkspaceTab[WorkspaceTabSelectionKey(workspaceID: workspaceID, tabID: tabID), default: 0]
    }

    func recordSelectionRevisionIfChanged(
        workspaceIndex: Int,
        tabIndex: Int,
        oldSelection: StoredSelection,
        newSelection: StoredSelection,
        reason: String
    ) {
        guard oldSelection != newSelection,
              workspaces.indices.contains(workspaceIndex),
              workspaces[workspaceIndex].composeTabs.indices.contains(tabIndex)
        else { return }
        let workspace = workspaces[workspaceIndex]
        let tabID = workspaces[workspaceIndex].composeTabs[tabIndex].id
        let key = WorkspaceTabSelectionKey(workspaceID: workspace.id, tabID: tabID)
        let revision = Self.allocateWorkspaceSelectionRevision()
        selectionRevisionByWorkspaceTab[key] = revision
        revisedSelectionByWorkspaceTab[key] = newSelection
        #if DEBUG
            var fields: [String: String] = [
                "workspaceID": restorePerfRecorder.shortID(workspace.id),
                "workspaceName": workspace.name,
                "tabID": restorePerfRecorder.shortID(tabID),
                "revision": "\(revision)",
                "reason": reason
            ]
            fields.merge(WorkspaceSaveSelectionSummary(tabID: tabID, selection: oldSelection).fields(prefix: "old")) { current, _ in current }
            fields.merge(WorkspaceSaveSelectionSummary(tabID: tabID, selection: newSelection).fields(prefix: "new")) { current, _ in current }
            restorePerfRecorder.event("workspaceSave.selectionRevision.recorded", fields: fields)
        #endif
    }
}
