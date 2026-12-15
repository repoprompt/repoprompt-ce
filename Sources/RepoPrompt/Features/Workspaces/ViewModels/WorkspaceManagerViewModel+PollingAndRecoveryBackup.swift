import Combine
import CryptoKit
import Foundation
import os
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
    // MARK: - STATE POLLING

    func collectWorkspaceState() -> (expandedFolders: [String], selection: StoredSelection, promptText: String, promptIDs: [UUID]) {
        let (name, base) = activeComposeTabContext()
        let snapshot = collectComposeTabSnapshot(name: name, base: base)
        return (snapshot.expandedFolders, snapshot.selection, snapshot.promptText, snapshot.selectedMetaPromptIDs)
    }

    static func selectionForSaveSnapshot(
        liveUISelection: StoredSelection,
        storedSelection: StoredSelection,
        canonicalSelection: StoredSelection?,
        canonicalTabID: UUID?,
        activeTabID: UUID
    ) -> WorkspaceSelectionForSaveDecision {
        if canonicalTabID == activeTabID, let canonicalSelection {
            return WorkspaceSelectionForSaveDecision(selection: canonicalSelection, owner: .canonicalCoordinator)
        }
        _ = liveUISelection // live UI is retained for diagnostics only; stored compose-tab state is canonical fallback.
        return WorkspaceSelectionForSaveDecision(selection: storedSelection, owner: .storedComposeTab)
    }

    func workspaceSaveMetadata(
        for workspace: WorkspaceModel,
        source: WorkspaceSaveSource,
        owner: WorkspaceSaveOwner? = nil
    ) -> WorkspaceSavePayloadMetadata {
        let activeTabID = workspace.activeComposeTabID ?? workspace.composeTabs.first?.id
        let activeSelection = activeTabID.flatMap { id in workspace.composeTabs.first(where: { $0.id == id })?.selection }
        let key = activeTabID.map { WorkspaceTabSelectionKey(workspaceID: workspace.id, tabID: $0) }
        let candidateRevision = selectionRevision(workspaceID: workspace.id, tabID: activeTabID)
        let recordedSelection = key.flatMap { revisedSelectionByWorkspaceTab[$0] }
        let revision = (candidateRevision > 0 && recordedSelection == activeSelection) ? candidateRevision : 0
        return WorkspaceSavePayloadMetadata(
            source: source,
            owner: owner ?? WorkspaceSaveOwner(windowID: promptViewModel.windowID, managerID: instanceID),
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            workspaceDateModified: workspace.dateModified,
            activeTabID: activeTabID,
            activeSelectionRevision: revision,
            activeSelection: activeSelection
        )
    }

    nonisolated static func metadata(
        for workspace: WorkspaceModel,
        source: WorkspaceSaveSource,
        owner: WorkspaceSaveOwner = .none,
        activeSelectionRevision: UInt64 = 0
    ) -> WorkspaceSavePayloadMetadata {
        let activeTabID = workspace.activeComposeTabID ?? workspace.composeTabs.first?.id
        let activeSelection = activeTabID.flatMap { id in workspace.composeTabs.first(where: { $0.id == id })?.selection }
        return WorkspaceSavePayloadMetadata(
            source: source,
            owner: owner,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            workspaceDateModified: workspace.dateModified,
            activeTabID: activeTabID,
            activeSelectionRevision: activeSelectionRevision,
            activeSelection: activeSelection
        )
    }

    #if DEBUG
        @MainActor
        func debugSelectionOwnerTraceEvent(_ phase: String, workspace explicitWorkspace: WorkspaceModel? = nil) {
            guard restorePerfRecorder.isEnabled else { return }
            let workspace = explicitWorkspace ?? activeWorkspace
            let workspaceTabID = workspace?.activeComposeTabID ?? workspace?.composeTabs.first?.id
            let workspaceTab = workspaceTabID.flatMap { id in
                workspace?.composeTabs.first(where: { $0.id == id }) ?? composeTab(with: id)
            }
            let coordinatorSnapshot = selectionCoordinator?.activeSelectionSnapshot(flushPendingUI: false)
            let uiSnapshot = fileManager.snapshotSelection()

            var fields: [String: String] = [
                "phase": phase,
                "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                "workspaceName": workspace?.name ?? "nil",
                "workspaceTabID": restorePerfRecorder.shortID(workspaceTabID),
                "promptTabID": restorePerfRecorder.shortID(promptViewModel.activeComposeTabID),
                "coordinatorTabID": restorePerfRecorder.shortID(coordinatorSnapshot?.tabID),
                "fileManagerTabID": restorePerfRecorder.shortID(fileManager.currentTabIDForDebugOwnerTrace)
            ]
            if let workspaceSelection = workspaceTab?.selection {
                fields.merge(WorkspaceSelectionDebugSignature.fields(for: workspaceSelection, prefix: "workspace")) { current, _ in current }
            }
            if let coordinatorSelection = coordinatorSnapshot?.selection {
                fields.merge(WorkspaceSelectionDebugSignature.fields(for: coordinatorSelection, prefix: "coordinator")) { current, _ in current }
            }
            fields.merge(WorkspaceSelectionDebugSignature.fields(for: uiSnapshot, prefix: "ui")) { current, _ in current }
            restorePerfRecorder.event("workspaceSelection.ownerTrace", fields: fields)
        }
    #endif

    func activeComposeTabContext() -> (String, ComposeTabState?) {
        guard let workspaceID = activeWorkspaceID,
              let index = workspaces.firstIndex(where: { $0.id == workspaceID })
        else {
            return ("Tab", nil)
        }
        let workspace = workspaces[index]
        let activeID = workspace.activeComposeTabID
        let tab = workspace.composeTabs.first(where: { $0.id == activeID }) ?? workspace.composeTabs.first
        let name = tab?.name ?? "Tab"
        return (name, tab)
    }

    func attachSelectionCoordinator(_ coordinator: WorkspaceSelectionCoordinator) {
        selectionCoordinator = coordinator
    }

    /// Coalesces high-frequency UI captures before issuing one durable working-state command.
    func publishWorkingDocumentToDomainAuthority(_ workspace: WorkspaceModel) {
        guard !workspace.isEphemeral,
              !agentAdmissionRecoveryOwnsWorkspace(workspace.id),
              let domainWorkspaceAuthorityClient
        else { return }
        guard let writeBaseline = fullDocumentWriteBaseline(workspaceID: workspace.id) else {
            requestFullDocumentAdoption(workspaceID: workspace.id)
            reportDomainAuthorityFailure(WorkspacePersistenceFailure(category: .workspaceChanged), workspaceID: workspace.id, operation: "working_commit")
            return
        }
        abandonAgentAdmissionRecoveryWorkingCommits(workspaceID: workspace.id)
        let workspaceID = workspace.id
        workingPublicationGenerationByWorkspaceID[workspaceID, default: 0] &+= 1
        let publicationGeneration = workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        let generation = domainWorkingCommitGeneration[workspaceID, default: 0] &+ 1
        domainWorkingCommitGeneration[workspaceID] = generation
        domainWorkingCommitTasks[workspaceID]?.cancel()
        let fileURL = workspaceFileURL(for: workspace)
        let operationID = UUID()
        let expectedWorkspaceRevision = writeBaseline.workingRevision
        let publishedStateVersion = stateVersionByWorkspaceID[workspaceID, default: 0]
        let permitsLocalDescendants = self.workspace(withID: workspaceID) == workspace
        domainWorkingCommitTasks[workspaceID] = Task { @MainActor [weak self] in
            defer {
                if self?.domainWorkingCommitGeneration[workspaceID] == generation {
                    self?.domainWorkingCommitTasks.removeValue(forKey: workspaceID)
                }
            }
            do {
                #if DEBUG
                    await self?.workingPublicationDidCaptureForTesting?(workspaceID)
                #endif
                try await Task.sleep(for: .milliseconds(200))
                guard let self,
                      domainWorkingCommitGeneration[workspaceID] == generation,
                      self.workspace(withID: workspaceID)?.isEphemeral == false
                else { return }
                let document = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: workspace, fileURL: fileURL)
                try Task.checkCancellation()
                guard domainWorkingCommitGeneration[workspaceID] == generation,
                      self.workspace(withID: workspaceID)?.isEphemeral == false
                else { return }
                try registerPendingFullDocumentWrite(
                    workspace, baseline: writeBaseline, operationIDs: [operationID],
                    permitsLocalDescendants: permitsLocalDescendants, preparedDigest: document.contentDigest
                )
                defer { pendingFullDocumentWrites.removeValue(forKey: operationID) }
                let outcome = try await domainWorkspaceAuthorityClient.replaceWorkingFailClosed(
                    document,
                    expectedWorkspaceRevision: expectedWorkspaceRevision,
                    operationID: operationID
                )
                #if DEBUG
                    let abandonAfterOutcome = cancelWorkingCommitAfterOutcomeWorkspaceIDsForTesting.remove(workspaceID) != nil
                #else
                    let abandonAfterOutcome = false
                #endif
                applyDomainAuthorityOutcome(outcome, workspaceID: workspaceID)
                // The authority applied these bytes even if this task was cancelled afterward.
                recordOwnWorkingCommit(
                    outcome,
                    workspaceID: workspaceID,
                    publicationGeneration: publicationGeneration
                )
                updateRecoveryBackupBlock(
                    after: outcome,
                    workspaceID: workspaceID,
                    draft: workspace,
                    stateVersion: publishedStateVersion,
                    committedPhase: .working
                )
                guard !abandonAfterOutcome, !Task.isCancelled, outcome.errorCode != .cancelled else { return }
                if !Self.isSuccessfulDomainOutcome(outcome) {
                    reportDomainAuthorityIssue(outcome, operation: "working_commit")
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.reportDomainAuthorityFailure(
                    error,
                    workspaceID: workspaceID,
                    operation: "working_commit"
                )
            }
        }
    }

    /// Presentation preparation only: flush the editor into this manager before calling. This
    /// joins the existing publisher and returns its exact canonical working bytes, not a saved
    /// session receipt or permission to start a provider. The host must still capture its own
    /// command/context/root resources afterward. Cancellation never cancels the shared publisher.
    func publishCanonicalComposeInput(workspaceID: UUID, tabID: UUID) async throws -> DomainWorkspaceSnapshot {
        try Task.checkCancellation()
        guard canCommitComposeTabPresentation(workspaceID: workspaceID),
              let authority = domainWorkspaceAuthorityClient,
              let workspace = workspace(withID: workspaceID), !workspace.isEphemeral,
              workspace.composeTabs.count(where: { $0.id == tabID }) == 1
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        let stateVersion = stateVersionByWorkspaceID[workspaceID, default: 0]
        let previousGeneration = domainWorkingCommitGeneration[workspaceID, default: 0]
        publishWorkingDocumentToDomainAuthority(workspace)
        guard let publisher = domainWorkingCommitTasks[workspaceID],
              let generation = domainWorkingCommitGeneration[workspaceID], generation != previousGeneration,
              let publicationGeneration = workingPublicationGenerationByWorkspaceID[workspaceID]
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        await publisher.value
        try Task.checkCancellation()
        guard !isPreparingForWindowClose,
              domainWorkingCommitGeneration[workspaceID] == generation,
              stateVersionByWorkspaceID[workspaceID, default: 0] == stateVersion,
              self.workspace(withID: workspaceID) == workspace,
              let committed = ownWorkingCommitProvenanceByWorkspaceID[workspaceID],
              committed.publicationGeneration == publicationGeneration
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        guard let canonical = await authority.canonicalWorkspaceSnapshot(workspaceID) else {
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        try Task.checkCancellation()
        guard !isPreparingForWindowClose,
              domainWorkingCommitGeneration[workspaceID] == generation,
              stateVersionByWorkspaceID[workspaceID, default: 0] == stateVersion,
              self.workspace(withID: workspaceID) == workspace,
              ownWorkingCommitProvenanceByWorkspaceID[workspaceID] == committed,
              canonical.health != .removed,
              canonical.revisions.workingRevision == committed.workingRevision,
              canonical.document.contentDigest == committed.contentDigest,
              canonical.contexts.contains(where: { $0.metadata.identity.contextID == tabID && $0.health != .removed })
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
        return canonical
    }

    /// Cache reuse requires model lineage, not merely a revision learned from a read or error.
    func hasAdoptedFullDocumentBaseline(workspaceID: UUID, contentDigest: String) -> Bool {
        adoptedFullDocumentGeneration(workspaceID: workspaceID, contentDigest: contentDigest) != nil
    }

    /// Cached local overlays must retain the exact model lineage from which they were captured.
    func adoptedFullDocumentGeneration(workspaceID: UUID, contentDigest: String) -> UInt64? {
        guard let baseline = fullDocumentWriteBaselines[workspaceID],
              baseline.contentDigest == contentDigest,
              baseline.adoptionGeneration == fullDocumentAdoptionGenerations[workspaceID, default: 0],
              let local = workspace(withID: workspaceID),
              workspaceFileURL(for: local) == baseline.fileURL
        else { return nil }
        return baseline.adoptionGeneration
    }

    /// Preserve an owned descendant of these exact canonical bytes, never infer a write baseline.
    func qualifiedDomainWorkspaceDescendant(_ record: DomainWorkspaceSnapshot) -> WorkspaceModel? {
        let workspaceID = record.document.workspaceID
        guard let local = workspace(withID: workspaceID), !local.isEphemeral,
              let baseline = fullDocumentWriteBaseline(workspaceID: workspaceID),
              baseline.workingRevision == record.revisions.workingRevision,
              baseline.contentDigest == record.document.contentDigest,
              baseline.fileURL == record.document.fileURL
        else { return nil }
        return local
    }

    func fullDocumentWriteBaseline(workspaceID: UUID) -> FullDocumentWriteBaseline? {
        guard catalogApplicationDepth == 0, !requiresFullCatalogReconciliation,
              let baseline = fullDocumentWriteBaselines[workspaceID],
              hasAdoptedFullDocumentBaseline(workspaceID: workspaceID, contentDigest: baseline.contentDigest),
              domainWorkspaceRevisionsByID[workspaceID]?.workingRevision == baseline.workingRevision,
              domainWorkspaceDigestsByID[workspaceID] == baseline.contentDigest
        else { return nil }
        return baseline
    }

    /// Presentation mutations need one qualified local descendant before selecting a writer.
    /// The subsequent domain save still checks the exact revision and document digest.
    func canCommitComposeTabPresentation(workspaceID: UUID) -> Bool {
        guard !isPreparingForWindowClose,
              let workspace = workspace(withID: workspaceID),
              !agentAdmissionRecoveryOwnsWorkspace(workspaceID),
              workspaceAgentAdmissionCoordinator.activeCount(for: workspaceID) == 0
        else { return false }
        return workspace.isEphemeral || fullDocumentWriteBaseline(workspaceID: workspaceID) != nil
    }

    private func preserveSameDocumentWriteBaseline(workspaceID: UUID, revisions: DomainRevisionState?, digest: String?) {
        guard let revisions, let digest,
              let baseline = fullDocumentWriteBaselines[workspaceID],
              baseline.contentDigest == digest,
              revisions.workingRevision >= baseline.workingRevision
        else { return }
        fullDocumentWriteBaselines[workspaceID] = FullDocumentWriteBaseline(
            workingRevision: revisions.workingRevision, contentDigest: digest,
            adoptionGeneration: baseline.adoptionGeneration, fileURL: baseline.fileURL
        )
    }

    func invalidateFullDocumentAdoption(workspaceID: UUID) {
        fullDocumentAdoptionGenerations[workspaceID, default: 0] &+= 1
        fullDocumentWriteBaselines.removeValue(forKey: workspaceID)
    }

    func adoptFullDocumentBaseline(workspaceID: UUID, revisions: DomainRevisionState, digest: String, fileURL: URL) {
        guard domainWorkspaceRevisionsByID[workspaceID]?.workingRevision == revisions.workingRevision,
              domainWorkspaceDigestsByID[workspaceID] == digest
        else { return }
        fullDocumentWriteBaselines[workspaceID] = FullDocumentWriteBaseline(
            workingRevision: revisions.workingRevision, contentDigest: digest,
            adoptionGeneration: fullDocumentAdoptionGenerations[workspaceID, default: 0], fileURL: fileURL
        )
    }

    func requestFullDocumentAdoption(workspaceID: UUID) {
        // The bridge's per-record cache gate forces an actual decode for this missing witness.
        // This requests its existing owned refresh, not another persistence or catalog owner.
        guard workspace(withID: workspaceID) != nil else { return }
        domainCatalogRefreshRequest?(false)
    }

    func registerPendingFullDocumentWrite(
        _ workspace: WorkspaceModel,
        baseline: FullDocumentWriteBaseline,
        operationIDs: [UUID],
        permitsLocalDescendants: Bool,
        preparedDigest: String? = nil
    ) throws {
        let currentBaseline = fullDocumentWriteBaseline(workspaceID: workspace.id)
        guard currentBaseline == baseline else {
            // A newer qualified lineage makes this captured write stale, but needs no catalog
            // adoption. Keep refusing the stale proposal without reloading every workspace.
            if currentBaseline == nil { requestFullDocumentAdoption(workspaceID: workspace.id) }
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        let digest = try preparedDigest ?? DomainWorkspaceAuthorityClient.documentDigest(for: workspace)
        var acknowledgedComposeTabEdits: [UUID: ComposeTabState] = [:]
        if !unpublishedComposeTabEdits.isEmpty {
            for tab in workspace.composeTabs {
                let identity = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: tab.id)
                if let edit = unpublishedComposeTabEdits[identity],
                   !Self.composeTabSnapshotHasMeaningfulChanges(tab, comparedTo: edit, touchModified: false)
                {
                    acknowledgedComposeTabEdits[tab.id] = edit
                }
            }
        }
        var acknowledgedLocalUnpublishedComposeTabIDs: Set<UUID> = []
        if let unpublishedTabIDs = localUnpublishedComposeTabIDs[workspace.id], !unpublishedTabIDs.isEmpty {
            for tab in workspace.composeTabs where unpublishedTabIDs.contains(tab.id) {
                acknowledgedLocalUnpublishedComposeTabIDs.insert(tab.id)
            }
        }
        let pending = PendingFullDocumentWrite(
            workspaceID: workspace.id, baseline: baseline,
            resultingRevision: baseline.workingRevision &+ (digest == baseline.contentDigest ? 0 : 1),
            contentDigest: digest,
            requiredLocalProposal: permitsLocalDescendants ? nil : workspace,
            acknowledgedComposeTabEdits: acknowledgedComposeTabEdits,
            acknowledgedLocalUnpublishedComposeTabIDs: acknowledgedLocalUnpublishedComposeTabIDs,
            acknowledgedDraftPresentations: draftPresentationsIncluded(in: workspace)
        )
        for operationID in operationIDs {
            pendingFullDocumentWrites[operationID] = pending
        }
    }

    func pendingFullDocumentWriteMatches(
        operationID: UUID?, workspaceID: UUID, workingRevision: UInt64, digest: String
    ) -> Bool {
        guard let operationID, let pending = pendingFullDocumentWrites[operationID],
              pending.workspaceID == workspaceID,
              pending.resultingRevision == workingRevision, pending.contentDigest == digest,
              fullDocumentAdoptionGenerations[workspaceID, default: 0] == pending.baseline.adoptionGeneration,
              let current = fullDocumentWriteBaselines[workspaceID],
              let local = workspace(withID: workspaceID),
              pending.requiredLocalProposal == nil || pending.requiredLocalProposal == local,
              workspaceFileURL(for: local) == pending.baseline.fileURL,
              current.fileURL == pending.baseline.fileURL,
              current == pending.baseline
              || (
                  current.workingRevision == workingRevision && current.contentDigest == digest
                      && current.adoptionGeneration == pending.baseline.adoptionGeneration
              )
        else { return false }
        return true
    }

    func pendingMetadataPatchWriteMatches(
        operationID: UUID?, workspaceID: UUID, workingRevision: UInt64
    ) -> Bool {
        guard let operationID, let pending = pendingMetadataPatchWrites[operationID],
              pending.workspaceID == workspaceID,
              fullDocumentAdoptionGenerations[workspaceID, default: 0] == pending.baseline.adoptionGeneration,
              let current = fullDocumentWriteBaselines[workspaceID],
              let local = workspace(withID: workspaceID),
              workspaceFileURL(for: local) == pending.baseline.fileURL,
              current.fileURL == pending.baseline.fileURL,
              current.adoptionGeneration == pending.baseline.adoptionGeneration,
              workingRevision == current.workingRevision &+ 1
              || workingRevision == current.workingRevision
        else { return false }
        return true
    }

    func acknowledgePendingFullDocumentWrite(
        _ outcome: DomainCommandOutcome, workspaceID: UUID, adoptsBaseline: Bool = true
    ) {
        guard Self.isSuccessfulDomainOutcome(outcome),
              let revisions = outcome.workspace?.revisions ?? outcome.after,
              let digest = outcome.workspace?.document.contentDigest ?? outcome.resultingDigest,
              let pending = pendingFullDocumentWrites[outcome.operationID],
              pending.workspaceID == workspaceID, pending.resultingRevision == revisions.workingRevision,
              pending.contentDigest == digest
        else { return }
        // This receipt proves the captured bytes were published even after a newer baseline arrives.
        acknowledgeComposeTabEdits(pending)
        guard adoptsBaseline, pendingFullDocumentWriteMatches(
            operationID: outcome.operationID, workspaceID: workspaceID,
            workingRevision: revisions.workingRevision, digest: digest
        )
        else { return }
        adoptFullDocumentBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest, fileURL: pending.baseline.fileURL)
    }

    struct DomainAuthorityIssueClearance {
        let issueID: UUID?
    }

    func applyDomainAuthorityOutcome(
        _ outcome: DomainCommandOutcome,
        workspaceID: UUID,
        issueClearance: DomainAuthorityIssueClearance? = nil
    ) {
        if let revisions = outcome.workspace?.revisions ?? outcome.after,
           let current = domainWorkspaceRevisionsByID[workspaceID],
           revisions.workingRevision < current.workingRevision || revisions.savedRevision < current.savedRevision
        {
            acknowledgePendingFullDocumentWrite(outcome, workspaceID: workspaceID, adoptsBaseline: false)
            return
        }
        applyDomainAuthorityBaseline(
            workspaceID: workspaceID,
            revisions: outcome.workspace?.revisions ?? outcome.after,
            digest: outcome.workspace?.document.contentDigest ?? outcome.resultingDigest,
            health: outcome.workspace?.health,
            catalogRevision: outcome.catalogRevision
        )
        acknowledgePendingFullDocumentWrite(outcome, workspaceID: workspaceID)
        if Self.isSuccessfulDomainOutcome(outcome),
           issueClearance == nil || issueClearance?.issueID == domainWorkspaceAuthorityIssue?.id,
           domainWorkspaceAuthorityIssue?.workspaceID == workspaceID,
           domainWorkspaceAuthorityIssue?.kind == .commandFailure
        {
            publishDomainAuthorityIssueIfChanged(nil)
        }
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_outcome")
    }

    func applyDomainAuthorityBaseline(
        workspaceID: UUID,
        revisions: DomainRevisionState,
        digest: String,
        health: DomainAuthorityHealth,
        catalogRevision: UInt64
    ) {
        if let current = domainWorkspaceRevisionsByID[workspaceID],
           revisions.workingRevision < current.workingRevision || revisions.savedRevision < current.savedRevision
        {
            return
        }
        preserveSameDocumentWriteBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest)
        domainWorkspaceRevisionsByID[workspaceID] = revisions
        domainWorkspaceDigestsByID[workspaceID] = digest
        observeDomainWorkspaceHealth(health, workspaceID: workspaceID)
        domainWorkspaceCatalogRevision = max(domainWorkspaceCatalogRevision, catalogRevision)
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_projection")
    }

    func applyDomainAuthorityBaseline(
        workspaceID: UUID,
        revisions: DomainRevisionState?,
        digest: String?,
        health: DomainAuthorityHealth?,
        catalogRevision: UInt64
    ) {
        if let revisions, let current = domainWorkspaceRevisionsByID[workspaceID],
           revisions.workingRevision < current.workingRevision || revisions.savedRevision < current.savedRevision
        {
            return
        }
        preserveSameDocumentWriteBaseline(workspaceID: workspaceID, revisions: revisions, digest: digest)
        if let revisions {
            domainWorkspaceRevisionsByID[workspaceID] = revisions
        }
        if let digest {
            domainWorkspaceDigestsByID[workspaceID] = digest
        }
        if let health {
            observeDomainWorkspaceHealth(health, workspaceID: workspaceID)
        }
        domainWorkspaceCatalogRevision = max(domainWorkspaceCatalogRevision, catalogRevision)
    }

    /// Stamp every authority observation, even an equal value: a suspended snapshot may contain
    /// an intermediate health state this manager never observed. Local edits do not use this owner.
    private func observeDomainWorkspaceHealth(_ health: DomainAuthorityHealth?, workspaceID: UUID) {
        incrementDomainAuthorityHealthGeneration()
        domainWorkspaceHealthByID[workspaceID] = health
        domainWorkspaceHealthGenerations[workspaceID] = health == nil ? nil : domainAuthorityHealthGeneration
    }

    func hasNewerConflictingDomainHealth(
        workspaceID: UUID, health: DomainAuthorityHealth, since generation: UInt64
    ) -> Bool {
        domainWorkspaceHealthGenerations[workspaceID, default: 0] > generation
            && domainWorkspaceHealthByID[workspaceID] != health
    }

    private func authorityIssue(
        workspaceID: UUID?,
        operation: String,
        health: DomainAuthorityHealth,
        diagnostic: String? = nil
    ) -> DomainWorkspaceAuthorityIssue? {
        switch health {
        case .writable:
            nil
        case let .externalConflict(reason):
            DomainWorkspaceAuthorityIssue(
                workspaceID: workspaceID,
                operation: operation,
                kind: .externalConflict,
                reason: reason,
                diagnostic: diagnostic
            )
        case let .degradedReadOnly(reason):
            DomainWorkspaceAuthorityIssue(
                workspaceID: workspaceID,
                operation: operation,
                kind: .degradedReadOnly,
                reason: reason,
                diagnostic: diagnostic
            )
        case .removed:
            DomainWorkspaceAuthorityIssue(
                workspaceID: workspaceID,
                operation: operation,
                kind: .removed,
                reason: health.reason,
                diagnostic: diagnostic
            )
        }
    }

    func publishDomainAuthorityIssueIfChanged(_ issue: DomainWorkspaceAuthorityIssue?) {
        let changed = domainWorkspaceAuthorityIssue?.workspaceID != issue?.workspaceID
            || domainWorkspaceAuthorityIssue?.operation != issue?.operation
            || domainWorkspaceAuthorityIssue?.kind != issue?.kind
            || domainWorkspaceAuthorityIssue?.reason != issue?.reason
            || domainWorkspaceAuthorityIssue?.diagnostic != issue?.diagnostic
        // Preserve the actual deduplicated ID, including a newer same-payload report during clearance.
        let nextIssue = changed ? issue : domainWorkspaceAuthorityIssue
        let targetChanged = latestDomainAuthorityIssuePublication != nextIssue
        latestDomainAuthorityIssuePublication = nextIssue
        guard changed || targetChanged else { return }
        // An ordinary no-op needs no generation. A reentrant same-payload report can still change
        // the pending clearance target and must advance replay, even before @Published assigns nil.
        domainAuthorityIssuePublicationGeneration += 1
        guard changed else { return }
        var generation: UInt64
        repeat {
            generation = domainAuthorityIssuePublicationGeneration
            setDomainWorkspaceAuthorityIssue(latestDomainAuthorityIssuePublication)
            // @Published sends before assignment: restore a reentrant request overwritten by this setter.
        } while generation != domainAuthorityIssuePublicationGeneration
            && domainWorkspaceAuthorityIssue != latestDomainAuthorityIssuePublication
    }

    func synchronizeDomainAuthorityIssueForActiveWorkspace(operation: String) {
        guard let activeWorkspaceID,
              let health = domainWorkspaceHealthByID[activeWorkspaceID]
        else { return }
        if let issue = authorityIssue(
            workspaceID: activeWorkspaceID,
            operation: operation,
            health: health
        ) {
            publishDomainAuthorityIssueIfChanged(issue)
        } else if let current = domainWorkspaceAuthorityIssue,
                  current.kind == .externalConflict
                  || current.kind == .degradedReadOnly
                  || current.kind == .removed
        {
            publishDomainAuthorityIssueIfChanged(nil)
        }
    }

    // MARK: - Recovery-backup blocks (#335)

    /// Records or clears the recovery-backup block a working commit or save outcome implies.
    /// `committedPhase` is the durability point a success reached.
    func updateRecoveryBackupBlock(
        after outcome: DomainCommandOutcome,
        workspaceID: UUID,
        draft: WorkspaceModel,
        stateVersion: Int,
        committedPhase: WorkspaceRecoveryBackupBlock.Phase
    ) {
        if Self.isSuccessfulDomainOutcome(outcome) {
            clearRecoveryBackupBlock(workspaceID: workspaceID, durableStateVersion: stateVersion, committedPhase: committedPhase)
        } else if outcome.errorCode == .recoveryBackupRequired {
            recordRecoveryBackupBlock(
                workspaceID: workspaceID,
                draft: draft,
                stateVersion: stateVersion,
                reason: outcome.diagnostic ?? "recovery_backup_unavailable",
                phase: outcome.recoveryBackupLocation == .savedDocument ? .saved : .working
            )
        }
    }

    func recordRecoveryBackupBlock(
        workspaceID: UUID,
        draft: WorkspaceModel,
        stateVersion: Int,
        reason: String,
        phase: WorkspaceRecoveryBackupBlock.Phase
    ) {
        // The window's current model is the newest draft; the refused payload is the fallback.
        let latest = workspace(withID: workspaceID) ?? draft
        if var block = recoveryBackupBlocks[workspaceID] {
            if !block.isConflicted {
                block.reason = reason
            }
            block.phase = block.phase == .saved || phase == .saved ? .saved : .working
            block.draft = latest
            block.draftStateVersion = max(block.draftStateVersion, stateVersion)
            setRecoveryBackupBlock(block, for: workspaceID)
        } else {
            let block = WorkspaceRecoveryBackupBlock(
                workspaceID: workspaceID,
                reason: reason,
                phase: phase,
                draft: latest,
                draftStateVersion: stateVersion,
                baseDigest: fullDocumentWriteBaselines[workspaceID]?.contentDigest
            )
            setRecoveryBackupBlock(block, for: workspaceID)
            captureRecoveryBackupBase(workspaceID: workspaceID, blockID: block.id)
        }
        Self.logger.error(
            "Workspace saves blocked until a recovery backup succeeds workspace=\(workspaceID.uuidString, privacy: .public) reason=\(reason, privacy: .public)"
        )
    }

    /// Captures the canonical contents the draft descends from, so newer canonical contents can
    /// be merged rather than overwritten. Left nil (and therefore conflicting) if the authority
    /// already moved past the draft's baseline.
    private func captureRecoveryBackupBase(workspaceID: UUID, blockID: UUID) {
        guard let domainWorkspaceAuthorityClient else { return }
        Task { @MainActor [weak self] in
            #if DEBUG
                await self?.recoveryBackupBaseCaptureGateForTesting?()
            #endif
            guard let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceID),
                  let self,
                  var block = recoveryBackupBlocks[workspaceID],
                  block.id == blockID,
                  block.base == nil,
                  snapshot.document.contentDigest == block.baseDigest,
                  let base = try? Self.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes,
                      fileURL: snapshot.document.fileURL
                  )
            else { return }
            block.base = base
            setRecoveryBackupBlock(block, for: workspaceID)
        }
    }

    /// Clears a block only when a save that captured at least the blocked draft reached the
    /// blocked phase's durability point (a working-copy commit never clears a saved block).
    func clearRecoveryBackupBlock(
        workspaceID: UUID,
        durableStateVersion: Int,
        committedPhase: WorkspaceRecoveryBackupBlock.Phase
    ) {
        guard let block = recoveryBackupBlocks[workspaceID],
              !block.isConflicted,
              durableStateVersion >= block.draftStateVersion,
              block.phase == .working || committedPhase == .saved
        else { return }
        removeRecoveryBackupBlock(for: workspaceID)
    }

    struct RecoveryBackupOverlay {
        var workspaces: [WorkspaceModel]
        /// Blocked workspaces whose local draft (or merge) replaces the projection.
        var heldWorkspaceIDs: Set<UUID> = []
        /// Merged drafts that now descend from the projected canonical contents.
        var adoptedWorkspaceIDs: Set<UUID> = []
    }

    /// Catalog reconciliation would replace a blocked workspace's unsaved draft with canonical
    /// bytes. Scoped to blocked workspaces only:
    /// - unchanged canonical contents keep the draft and its write baseline;
    /// - newer canonical contents are merged onto the draft at compose-tab level and the merged
    ///   draft adopts the newer baseline, so working commits keep journaling it;
    /// - a conflicting change fails closed: the draft stays visible, saving is refused, and the
    ///   CAS witness is dropped so nothing can overwrite the newer contents.
    func applyingRecoveryBackupDraftOverlay(
        to projection: [WorkspaceModel],
        decodedWorkspaceIDs: Set<UUID>,
        projectedDigestsByWorkspaceID: [UUID: String]
    ) -> RecoveryBackupOverlay {
        var overlay = RecoveryBackupOverlay(workspaces: projection)
        guard !recoveryBackupBlocks.isEmpty else { return overlay }
        var retainedBlocks: [UUID: WorkspaceRecoveryBackupBlock] = [:]
        for index in overlay.workspaces.indices {
            let workspaceID = overlay.workspaces[index].id
            guard var block = recoveryBackupBlocks[workspaceID] else { continue }
            let canonical = overlay.workspaces[index]
            let draft = workspace(withID: workspaceID) ?? block.draft
            let canonicalDigest = projectedDigestsByWorkspaceID[workspaceID]
            // The base comes only from decoded authority bytes (`captureRecoveryBackupBase`), never
            // from this projected row: while the write baseline matches, the projection may be the
            // window's own draft. An unknown base keeps holding the draft.
            if !decodedWorkspaceIDs.contains(workspaceID) || block.isConflicted || canonicalDigest == block.baseDigest {
                overlay.workspaces[index] = draft
                overlay.heldWorkspaceIDs.insert(workspaceID)
                block.draft = draft
                retainedBlocks[workspaceID] = block
                continue
            }
            let result: WorkspaceRecoveryDraftMerge.Result = if let base = block.base {
                WorkspaceRecoveryDraftMerge.merge(base: base, draft: draft, canonical: canonical)
            } else {
                .conflict([workspaceID])
            }
            switch result {
            case let .merged(merged) where merged == canonical && block.phase == .working:
                // Nothing of the draft remains uncommitted; the canonical contents win normally.
                continue
            case let .merged(merged):
                // The merged draft is journaled from the newer baseline, but saving stays blocked
                // until a saved commit succeeds; holding it also keeps a later, staler projection
                // from replacing it. Once the canonical contents catch up, the block simply rebases.
                overlay.workspaces[index] = merged
                overlay.heldWorkspaceIDs.insert(workspaceID)
                if merged != canonical {
                    overlay.adoptedWorkspaceIDs.insert(workspaceID)
                }
                block.draft = merged
                // Re-captured from decoded authority bytes for the new digest (never this row).
                block.base = nil
                block.baseDigest = canonicalDigest
                block.phase = .saved
                retainedBlocks[workspaceID] = block
                captureRecoveryBackupBase(workspaceID: workspaceID, blockID: block.id)
            case let .conflict(tabIDs):
                overlay.workspaces[index] = draft
                overlay.heldWorkspaceIDs.insert(workspaceID)
                invalidateFullDocumentAdoption(workspaceID: workspaceID)
                block.draft = draft
                block.conflictingTabIDs = tabIDs
                block.reason = "conflicting_changes"
                retainedBlocks[workspaceID] = block
            }
        }
        // A workspace that left the catalog (explicit deletion) takes its block with it.
        if retainedBlocks != recoveryBackupBlocks {
            replaceRecoveryBackupBlocks(retainedBlocks)
        }
        return overlay
    }

    /// After a merged draft is installed, it descends from the projected canonical contents:
    /// adopt that baseline and journal the merged draft as working state.
    func adoptRecoveryBackupMerges(_ workspaceIDs: Set<UUID>) {
        for workspaceID in workspaceIDs {
            guard let revisions = domainWorkspaceRevisionsByID[workspaceID],
                  let digest = domainWorkspaceDigestsByID[workspaceID],
                  let merged = workspace(withID: workspaceID)
            else { continue }
            adoptFullDocumentBaseline(
                workspaceID: workspaceID,
                revisions: revisions,
                digest: digest,
                fileURL: domainWorkspaceFileURLsByID[workspaceID] ?? workspaceFileURL(for: merged)
            )
            Task { @MainActor [weak self] in
                self?.publishWorkingDocumentToDomainAuthority(merged)
            }
        }
    }

    /// One bounded save attempt for a blocked workspace. A conflicted draft is never saved: newer
    /// contents from another writer are not overwritten.
    @discardableResult
    func retryRecoveryBackupBlockedSave(workspaceID: UUID) async -> Bool {
        guard let block = recoveryBackupBlocks[workspaceID],
              !block.isConflicted,
              let index = workspaceIndex(for: workspaceID)
        else { return false }
        let result = await saveWorkspaceAsync(
            workspaceID: workspaceID,
            fileURL: workspaceFileURL(for: workspaces[index]),
            source: "recoveryBackupRetry",
            remainingRetryCount: 0
        )
        if case .success = result {
            return recoveryBackupBlocks[workspaceID] == nil
        }
        return false
    }

    #if DEBUG
        func recordRecoveryBackupBlockForTesting(
            workspaceID: UUID,
            draft: WorkspaceModel,
            stateVersion: Int,
            phase: WorkspaceRecoveryBackupBlock.Phase
        ) {
            recordRecoveryBackupBlock(
                workspaceID: workspaceID,
                draft: draft,
                stateVersion: stateVersion,
                reason: "injected",
                phase: phase
            )
        }

        func applyRecoveryBackupCommitForTesting(
            workspaceID: UUID,
            stateVersion: Int,
            committedPhase: WorkspaceRecoveryBackupBlock.Phase
        ) {
            clearRecoveryBackupBlock(workspaceID: workspaceID, durableStateVersion: stateVersion, committedPhase: committedPhase)
        }
    #endif

    /// Explicitly drops a blocked draft and reloads the authority's current contents.
    func discardRecoveryBlockedDraft(workspaceID: UUID) {
        guard removeRecoveryBackupBlock(for: workspaceID) != nil else { return }
        invalidateFullDocumentAdoption(workspaceID: workspaceID)
        requestFullDocumentAdoption(workspaceID: workspaceID)
    }

    func reportDomainAuthorityIssue(_ outcome: DomainCommandOutcome, operation: String) {
        let workspaceID = outcome.workspace?.document.workspaceID
        if let workspace = outcome.workspace,
           let healthIssue = authorityIssue(
               workspaceID: workspaceID,
               operation: operation,
               health: workspace.health,
               diagnostic: outcome.diagnostic
           )
        {
            publishDomainAuthorityIssueIfChanged(healthIssue)
        } else {
            publishDomainAuthorityIssueIfChanged(DomainWorkspaceAuthorityIssue(
                workspaceID: workspaceID,
                operation: operation,
                kind: .commandFailure,
                diagnostic: outcome.diagnostic ?? outcome.disposition.rawValue
            ))
        }
        if let workspaceID,
           let workspace = workspace(withID: workspaceID)
        {
            workspaceSaveTracer.event(
                "workspaceSave.domain.rejected",
                metadata: workspaceSaveMetadata(for: workspace, source: .directUnknown),
                url: workspaceFileURL(for: workspace),
                extra: [
                    "operation": operation,
                    "disposition": outcome.disposition.rawValue,
                    "errorCode": outcome.errorCode?.rawValue ?? "none",
                    "authorityHealth": String(describing: outcome.workspace?.health ?? .removed),
                    "authorityReason": outcome.workspace?.health.reason ?? "none"
                ]
            )
        }
    }

    func reportDomainProjectionFailure(_ error: Error) {
        domainProjectionReportGeneration += 1
        publishDomainAuthorityIssueIfChanged(DomainWorkspaceAuthorityIssue(
            workspaceID: nil,
            operation: "projection",
            kind: .projectionFailure,
            diagnostic: error.localizedDescription
        ))
    }

    func reportDomainAuthorityFailure(
        _ error: Error,
        workspaceID: UUID?,
        operation: String
    ) {
        publishDomainAuthorityIssueIfChanged(DomainWorkspaceAuthorityIssue(
            workspaceID: workspaceID,
            operation: operation,
            kind: .commandFailure,
            diagnostic: error.localizedDescription
        ))
        Self.logger.error("Domain workspace authority \(operation, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
    }

    func reportWindowRestoreFailure(_ error: Error, workspaceID: UUID?) {
        guard !isPreparingForWindowClose else { return }
        reportDomainAuthorityFailure(error, workspaceID: workspaceID, operation: "window_restore")
        guard !isPreparingForWindowClose else { return }
        setPendingWorkspaceSwitchBlockedNotice(WorkspaceSwitchBlockedNotice(message: error.localizedDescription))
    }

    func refreshDomainWorkspaceAuthority() async {
        guard let domainWorkspaceAuthorityClient else { return }
        let snapshot = await domainWorkspaceAuthorityClient.reloadExternalChanges()
        for workspace in snapshot.workspaces {
            let workspaceID = workspace.document.workspaceID
            applyDomainAuthorityBaseline(
                workspaceID: workspaceID,
                revisions: workspace.revisions,
                digest: workspace.document.contentDigest,
                health: workspace.health,
                catalogRevision: snapshot.catalogRevision
            )
            if currentDomainAuthorityIsWritableAndDecodable(workspace, workspaceID: workspaceID) {
                await retryRetainedAgentAdmissionRecoveriesAfterWritableAuthorityRefresh(
                    workspaceID: workspaceID
                )
            }
        }
        synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "external_refresh")
    }

    func domainAuthorityAdmissionIssue(for workspaceID: UUID) async -> DomainWorkspaceAuthorityIssue? {
        guard let domainWorkspaceAuthorityClient else { return nil }
        guard let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceID) else {
            return authorityIssue(
                workspaceID: workspaceID,
                operation: "agent_admission",
                health: .removed
            )
        }
        applyDomainAuthorityBaseline(
            workspaceID: workspaceID,
            revisions: snapshot.revisions,
            digest: snapshot.document.contentDigest,
            health: snapshot.health,
            catalogRevision: domainWorkspaceCatalogRevision
        )
        if currentDomainAuthorityIsWritableAndDecodable(snapshot, workspaceID: workspaceID) {
            await retryRetainedAgentAdmissionRecoveriesAfterWritableAuthorityRefresh(
                workspaceID: workspaceID
            )
        }
        return authorityIssue(
            workspaceID: workspaceID,
            operation: "agent_admission",
            health: snapshot.health
        )
    }

    private func currentDomainAuthorityIsWritableAndDecodable(
        _ snapshot: DomainWorkspaceSnapshot,
        workspaceID: UUID
    ) -> Bool {
        guard snapshot.document.workspaceID == workspaceID,
              snapshot.health.acceptsMutations,
              let workspace = try? Self.decodeDomainWorkspaceProjection(
                  documentBytes: snapshot.document.documentBytes,
                  fileURL: snapshot.document.fileURL
              )
        else { return false }
        return workspace.id == workspaceID
    }

    /// The existing writable-authority admission check is the production trigger for a retained
    /// recovery. Eligibility follows the current canonical snapshot rather than the historical
    /// failure category; the recovery body rechecks health and exact identity before mutation.
    /// Undecodable current bytes therefore remain blocked without an overwrite, while a repaired
    /// document becomes eligible on the next existing authority, admission, or async-save refresh.
    private func retryRetainedAgentAdmissionRecoveriesAfterWritableAuthorityRefresh(
        workspaceID: UUID
    ) async {
        let recoveryIDs = retainedProvisionalAgentAdmissionRecoveryIDs(for: workspaceID)
            .sorted { $0.uuidString < $1.uuidString }
        for recoveryID in recoveryIDs {
            guard let state = retainedProvisionalAgentAdmissionRecoveryState(recoveryID: recoveryID),
                  case .blockedManual = state
            else { continue }
            _ = await retryRetainedProvisionalAgentAdmissionRecovery(recoveryID: recoveryID)
        }
    }

    static func isSuccessfulDomainOutcome(_ outcome: DomainCommandOutcome) -> Bool {
        outcome.disposition == .applied
            || outcome.disposition == .unchanged
            || outcome.disposition == .deduplicated
    }

    private struct AuthorityIncompleteRestoreCandidate {
        let workspaceID: UUID
        let savedFileURL: URL
    }

    private enum SavedConsolidationMarkerStatus {
        case marked
        case unmarked
        case unreadable
    }

    struct AuthorityIncompleteRestoreState {
        let workspace: WorkspaceModel
        let fileURL: URL
        let revisions: DomainRevisionState
        let contentDigest: String
        let health: DomainAuthorityHealth
        let catalogRevision: UInt64
    }

    enum AuthorityConsolidatedRestoreClassification {
        case clear
        case unowned
        case retired
        case incomplete(AuthorityIncompleteRestoreState)
        case unavailable
        case stale
    }

    func publishPendingConsolidatedRestoreIDs() {
        let pending = activeConsolidatedRestoreIDs
            .union(authorityIncompleteConsolidatedRestoreIDs)
        if pendingConsolidatedRestoreIDs != pending {
            setPendingConsolidatedRestoreIDs(pending)
        }
    }

    func removeConsolidatedRestoreTracking(workspaceID: UUID) {
        cancelAuthorityRestoreClassification()
        activeConsolidatedRestoreIDs.remove(workspaceID)
        authorityIncompleteConsolidatedRestoreIDs.remove(workspaceID)
        publishPendingConsolidatedRestoreIDs()
    }

    private func authorityIncompleteRestoreCandidates(
        workspaces: [WorkspaceModel],
        fileURLsByWorkspaceID: [UUID: URL],
        revisionsByWorkspaceID: [UUID: DomainRevisionState]
    ) -> [AuthorityIncompleteRestoreCandidate] {
        workspaces.compactMap { workspace in
            guard workspace.consolidatedIntoWorkspaceID == nil,
                  revisionsByWorkspaceID[workspace.id]?.dirtyRevision != nil,
                  let fileURL = fileURLsByWorkspaceID[workspace.id]
            else { return nil }
            return AuthorityIncompleteRestoreCandidate(
                workspaceID: workspace.id,
                savedFileURL: fileURL
            )
        }
    }

    /// Reads the saved workspace document directly. The decode cache represents presentation
    /// state and may already contain the marker-cleared working document, so it cannot classify
    /// whether the separate saved phase completed.
    private nonisolated static func savedConsolidationMarkerStatus(
        for candidate: AuthorityIncompleteRestoreCandidate
    ) -> SavedConsolidationMarkerStatus {
        guard FileManager.default.fileExists(atPath: candidate.savedFileURL.path) else {
            return .unreadable
        }
        do {
            let data = try Data(contentsOf: candidate.savedFileURL)
            let saved = try JSONDecoder().decode(WorkspaceModel.self, from: data)
            guard saved.id == candidate.workspaceID else { return .unreadable }
            return saved.consolidatedIntoWorkspaceID == nil ? .unmarked : .marked
        } catch {
            return .unreadable
        }
    }

    /// Check the persisted marker without changing the presenting window's restore classification.
    static func savedWorkspaceIsUnmarked(id: UUID, fileURL: URL) async -> Bool {
        let candidate = AuthorityIncompleteRestoreCandidate(workspaceID: id, savedFileURL: fileURL)
        let isUnmarked: Bool? = await DomainWorkspaceAuthorityClient.folderProbe.read {
            if case .unmarked = Self.savedConsolidationMarkerStatus(for: candidate) { return true }
            return false
        }
        return isUnmarked == true
    }

    private nonisolated static func authorityIncompleteRestoreIDs(
        from candidates: [AuthorityIncompleteRestoreCandidate]
    ) async -> Set<UUID> {
        await Task.detached(priority: .utility) {
            Set(candidates.compactMap { candidate in
                switch Self.savedConsolidationMarkerStatus(for: candidate) {
                case .marked, .unreadable:
                    candidate.workspaceID
                case .unmarked:
                    nil
                }
            })
        }.value
    }

    func cancelAuthorityRestoreClassification() {
        authorityIncompleteRestoreClassificationTask?.cancel()
        authorityIncompleteRestoreClassificationTask = nil
        authorityRestoreClassificationAttemptID = nil
        authorityRestoreClassificationCoverage.pendingScopedAttemptID = nil
    }

    private func beginAuthorityRestoreClassification(publicationSequence: UInt64) -> UUID? {
        guard !isPreparingForWindowClose, !Task.isCancelled,
              publicationSequence >= lastDomainProjectionSequence,
              publicationSequence >= lastAuthorityRecoveryClassificationSequence
        else { return nil }
        cancelAuthorityRestoreClassification()
        let attemptID = UUID()
        authorityRestoreClassificationAttemptID = attemptID
        lastAuthorityRecoveryClassificationSequence = publicationSequence
        return attemptID
    }

    private func ownsAuthorityRestoreClassification(_ attemptID: UUID, publicationSequence: UInt64) -> Bool {
        authorityRestoreClassificationAttemptID == attemptID
            && !isPreparingForWindowClose && !Task.isCancelled
            && publicationSequence >= lastDomainProjectionSequence
            && publicationSequence >= lastAuthorityRecoveryClassificationSequence
    }

    func completedAuthorityRestoreClassification(_ result: AuthorityRestoreClassificationResult) -> Bool {
        guard case let .completed(attemptID, publicationSequence) = result else { return false }
        return ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence)
    }

    @discardableResult
    func scheduleAuthorityIncompleteRestoreClassification(
        workspaces: [WorkspaceModel],
        fileURLsByWorkspaceID: [UUID: URL],
        revisionsByWorkspaceID: [UUID: DomainRevisionState],
        publicationSequence: UInt64,
        unavailableWorkspaceIDs: Set<UUID> = [],
        preservingCurrentCoverage: Bool = false
    ) -> Task<AuthorityRestoreClassificationResult, Never> {
        // Retry must not revoke unfinished scoped work or overwrite newer member evidence.
        guard !preservingCurrentCoverage || authorityRestoreClassificationCoverage.pendingScopedAttemptID == nil else {
            return Task { .superseded }
        }
        let protectedIDs = unavailableWorkspaceIDs.union(preservingCurrentCoverage ? authorityRestoreClassificationCoverage.protectedIDs : [])
        guard let attemptID = beginAuthorityRestoreClassification(publicationSequence: publicationSequence) else {
            return Task { .superseded }
        }
        authorityRestoreClassificationCoverage.protectedIDs = protectedIDs
        let candidates = authorityIncompleteRestoreCandidates(
            workspaces: workspaces.filter { !protectedIDs.contains($0.id) },
            fileURLsByWorkspaceID: fileURLsByWorkspaceID,
            revisionsByWorkspaceID: revisionsByWorkspaceID
        )
        let candidateIDs = Set(candidates.map(\.workspaceID))
        // Unknown is not saved-phase evidence. Genuine absence/non-candidacy still clears guards.
        authorityIncompleteConsolidatedRestoreIDs.formIntersection(candidateIDs.union(protectedIDs))
        publishPendingConsolidatedRestoreIDs()
        guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence) else {
            return Task { .superseded }
        }
        guard !candidates.isEmpty else {
            return Task { .completed(attemptID: attemptID, publicationSequence: publicationSequence) }
        }

        let task = Task<AuthorityRestoreClassificationResult, Never> { @MainActor [weak self] in
            guard let self,
                  ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence)
            else { return .superseded }
            #if DEBUG
                await beforeAuthorityRestoreSavedReadForTesting?(nil)
            #endif
            guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence) else { return .superseded }
            let incompleteIDs = await Self.authorityIncompleteRestoreIDs(from: candidates)
            guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence) else { return .superseded }
            // Consult live guards, never a pre-await capture. The attempt owns both membership and results.
            authorityIncompleteConsolidatedRestoreIDs = incompleteIDs.union(
                authorityIncompleteConsolidatedRestoreIDs.intersection(protectedIDs)
            )
            publishPendingConsolidatedRestoreIDs()
            guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: publicationSequence) else { return .superseded }
            authorityIncompleteRestoreClassificationTask = nil
            return .completed(attemptID: attemptID, publicationSequence: publicationSequence)
        }
        authorityIncompleteRestoreClassificationTask = task
        return task
    }

    @discardableResult
    func refreshAuthorityIncompleteRestoreClassification(
        workspaces: [WorkspaceModel],
        fileURLsByWorkspaceID: [UUID: URL],
        revisionsByWorkspaceID: [UUID: DomainRevisionState],
        publicationSequence: UInt64,
        unavailableWorkspaceIDs: Set<UUID>,
        preservingCurrentCoverage: Bool = false
    ) async -> AuthorityRestoreClassificationResult {
        // Cleanup/inventory supersede, then join, the same owner used by accepted projections.
        // A scoped attempt can revoke coverage of unrelated candidates: task termination alone
        // does not certify completion. Cleanup must require the still-current completion witness.
        let task = scheduleAuthorityIncompleteRestoreClassification(
            workspaces: workspaces, fileURLsByWorkspaceID: fileURLsByWorkspaceID,
            revisionsByWorkspaceID: revisionsByWorkspaceID, publicationSequence: publicationSequence,
            unavailableWorkspaceIDs: unavailableWorkspaceIDs, preservingCurrentCoverage: preservingCurrentCoverage
        )
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return completedAuthorityRestoreClassification(result) ? result : .superseded
    }

    /// Revalidates one workspace's consolidated-restore state against the authority.
    ///
    /// Read only the target's authoritative document and recovery state. Catalog-wide bootstrap
    /// and reconciliation must not hold the window's only workspace switch.
    func refreshAuthorityConsolidatedRestoreClassification(
        workspaceID: UUID
    ) async -> AuthorityConsolidatedRestoreClassification {
        guard let domainWorkspaceAuthorityClient else { return .clear }
        guard let target = workspace(withID: workspaceID) else { return .unavailable }
        let snapshot = await domainWorkspaceAuthorityClient.activationSnapshot(
            workspaceID: workspaceID,
            fileURL: workspaceFileURL(for: target)
        )
        // Even unknown scoped evidence supersedes an older bulk classifier. It cannot authorize
        // a saved-phase read, but must revoke that older attempt before preserving the live guard.
        guard let attemptID = beginAuthorityRestoreClassification(publicationSequence: snapshot.publicationSequence) else { return .stale }
        authorityRestoreClassificationCoverage.protectedIDs.insert(workspaceID)
        authorityRestoreClassificationCoverage.pendingScopedAttemptID = attemptID
        defer {
            if authorityRestoreClassificationCoverage.pendingScopedAttemptID == attemptID {
                authorityRestoreClassificationCoverage.pendingScopedAttemptID = nil
            }
        }
        guard let authoritative = snapshot.workspace else { return .unowned }
        guard let working = try? decodeDomainWorkspaceCatalogRecord(authoritative) else { return .unavailable }

        if working.consolidatedIntoWorkspaceID != nil {
            authorityIncompleteConsolidatedRestoreIDs.remove(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .retired
        }
        guard authoritative.revisions.dirtyRevision != nil else {
            authorityIncompleteConsolidatedRestoreIDs.remove(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .clear
        }

        let candidate = AuthorityIncompleteRestoreCandidate(
            workspaceID: workspaceID,
            savedFileURL: authoritative.document.fileURL
        )
        #if DEBUG
            await beforeAuthorityRestoreSavedReadForTesting?(workspaceID)
        #endif
        guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: snapshot.publicationSequence) else { return .stale }
        let savedStatus = await Task.detached(priority: .utility) {
            Self.savedConsolidationMarkerStatus(for: candidate)
        }.value
        guard ownsAuthorityRestoreClassification(attemptID, publicationSequence: snapshot.publicationSequence) else { return .stale }
        switch savedStatus {
        case .marked:
            authorityIncompleteConsolidatedRestoreIDs.insert(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .incomplete(AuthorityIncompleteRestoreState(
                workspace: working,
                fileURL: authoritative.document.fileURL,
                revisions: authoritative.revisions,
                contentDigest: authoritative.document.contentDigest,
                health: authoritative.health,
                catalogRevision: snapshot.catalogRevision
            ))
        case .unmarked:
            authorityIncompleteConsolidatedRestoreIDs.remove(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .clear
        case .unreadable:
            authorityIncompleteConsolidatedRestoreIDs.insert(workspaceID)
            publishPendingConsolidatedRestoreIDs()
            return .unavailable
        }
    }

    /// Disk load may observe the older saved phase while authority already owns a newer working
    /// lifecycle transition. Authority-backed activation therefore proceeds only from a fresh,
    /// clear classification, followed by one final local projection check.
    func canActivateWorkspaceAfterAuthorityCheck(workspaceID: UUID) async -> Bool {
        guard let target = workspace(withID: workspaceID), !target.isSystemWorkspace else { return false }
        if domainWorkspaceAuthorityClient != nil, !target.isEphemeral {
            switch await refreshAuthorityConsolidatedRestoreClassification(workspaceID: workspaceID) {
            case .clear:
                break
            case .unowned:
                guard let creation = pendingPersistentWorkspaceCreationsByWorkspaceID[workspaceID] else {
                    return false
                }
                do {
                    let outcome = try await creation.join()
                    guard Self.isSuccessfulDomainOutcome(outcome) else { return false }
                } catch {
                    return false
                }
                guard case .clear = await refreshAuthorityConsolidatedRestoreClassification(
                    workspaceID: workspaceID
                ) else {
                    return false
                }
            case .retired, .incomplete(_), .unavailable, .stale:
                return false
            }
        }
        guard let current = workspace(withID: workspaceID) else { return false }
        return current.consolidatedIntoWorkspaceID == nil
            && !pendingConsolidatedRestoreIDs.contains(workspaceID)
    }

    func isOlderDomainRevision(_ revision: DomainRevisionState, workspaceID: UUID) -> Bool {
        guard let current = domainWorkspaceRevisionsByID[workspaceID] else { return false }
        return revision.workingRevision < current.workingRevision || revision.savedRevision < current.savedRevision
    }

    func applyDomainMetadataSnapshot(
        revisions: [UUID: DomainRevisionState], digests: [UUID: String], health: [UUID: DomainAuthorityHealth], catalogRevision: UInt64,
        retainingWorkspaceIDs: Set<UUID> = []
    ) {
        for id in domainWorkspaceRevisionsByID.keys where revisions[id] == nil && !retainingWorkspaceIDs.contains(id) {
            domainWorkspaceRevisionsByID.removeValue(forKey: id)
            domainWorkspaceDigestsByID.removeValue(forKey: id)
            observeDomainWorkspaceHealth(nil, workspaceID: id)
            invalidateFullDocumentAdoption(workspaceID: id)
            forgetWorkingPublicationTracking(workspaceID: id)
        }
        for (id, revision) in revisions where !isOlderDomainRevision(revision, workspaceID: id) {
            preserveSameDocumentWriteBaseline(workspaceID: id, revisions: revision, digest: digests[id])
            domainWorkspaceRevisionsByID[id] = revision
            domainWorkspaceDigestsByID[id] = digests[id]
            observeDomainWorkspaceHealth(health[id], workspaceID: id)
        }
        domainWorkspaceCatalogRevision = max(domainWorkspaceCatalogRevision, catalogRevision)
    }
}
