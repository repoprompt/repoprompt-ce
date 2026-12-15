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
    // MARK: - CRUD

    func previewLeakedTestWorkspaces(
        protectedWorkspaceIDs: Set<UUID>
    ) async -> WorkspaceLeakCleanupPreview {
        guard let domainWorkspaceAuthorityClient else { return .empty }
        let snapshot = await domainWorkspaceAuthorityClient.snapshot()
        let records = snapshot.workspaces.compactMap { authoritative -> WorkspaceLeakCleanupRecord? in
            let metadata = authoritative.document.metadata
            guard let fixtureIdentity = Self.leakedTestFixtureIdentity(metadata) else { return nil }
            guard let workspace = try? Self.decodeDomainWorkspaceProjection(
                documentBytes: authoritative.document.documentBytes,
                fileURL: authoritative.document.fileURL
            ) else { return nil }

            let blockReason: String? = if metadata.isSystemWorkspace {
                "System workspaces cannot be deleted."
            } else if protectedWorkspaceIDs.contains(metadata.workspaceID) {
                "Workspace is active in an open window."
            } else {
                nil
            }
            return WorkspaceLeakCleanupRecord(
                workspace: workspace,
                fileURL: authoritative.document.fileURL,
                evidence: fixtureIdentity.evidence,
                deletionBlockReason: blockReason
            )
        }.sorted {
            if $0.workspace.name != $1.workspace.name {
                return $0.workspace.name.localizedCaseInsensitiveCompare($1.workspace.name) == .orderedAscending
            }
            return $0.id.uuidString < $1.id.uuidString
        }
        return WorkspaceLeakCleanupPreview(catalogRevision: snapshot.catalogRevision, records: records)
    }

    func deleteWorkspacesAsync(
        workspaceIDs: Set<UUID>,
        closeOpenWorkspaces: Bool = false,
        leakedTestFixtureWorkspaceIDs: Set<UUID> = []
    ) async -> WorkspaceBulkDeleteResult {
        var result = WorkspaceBulkDeleteResult()
        guard let domainWorkspaceAuthorityClient else {
            result.requestFailureReason = "Authoritative workspace runtime is unavailable; no records were changed."
            return result
        }

        let deletionClaim: WorkspaceActivityCoordinator.DeletionClaim = if closeOpenWorkspaces {
            await workspaceActivityCoordinator.claimConfirmedDeletion(workspaceIDs: workspaceIDs)
        } else {
            workspaceActivityCoordinator.claimDeletion(workspaceIDs: workspaceIDs)
        }
        defer { workspaceActivityCoordinator.releaseDeletion(deletionClaim.lease) }
        result.skippedReasonsByWorkspaceID = deletionClaim.blockedReasonsByWorkspaceID

        var snapshot = await domainWorkspaceAuthorityClient.snapshot()
        var snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
            ($0.document.workspaceID, $0)
        })
        for workspaceID in deletionClaim.lease.workspaceIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let authoritative = snapshotsByID[workspaceID] else {
                guard let localWorkspace = workspace(withID: workspaceID),
                      localWorkspace.isEphemeral
                else {
                    result.alreadyAbsentWorkspaceIDs.append(workspaceID)
                    continue
                }
                if leakedTestFixtureWorkspaceIDs.contains(workspaceID),
                   !Self.isLeakedTestFixture(localWorkspace)
                {
                    result.skippedReasonsByWorkspaceID[workspaceID] = "Workspace no longer matches the reviewed test-fixture evidence."
                    continue
                }
                if let blockReason = Self.localEphemeralDeletionBlockReason(localWorkspace) {
                    result.skippedReasonsByWorkspaceID[workspaceID] = blockReason
                    continue
                }
                let workspaceDirectory = workspaceDirectory(for: localWorkspace)
                await finalizeWorkspaceDeletion(
                    localWorkspace,
                    workspaceDirectory: workspaceDirectory,
                    saveLegacyIndex: false,
                    cleanupLocalArtifacts: true
                )
                result.deletedWorkspaceIDs.append(workspaceID)
                continue
            }
            let metadata = authoritative.document.metadata
            if leakedTestFixtureWorkspaceIDs.contains(workspaceID),
               !Self.isLeakedTestFixture(metadata)
            {
                result.skippedReasonsByWorkspaceID[workspaceID] = "Workspace no longer matches the reviewed test-fixture evidence."
                continue
            }
            if metadata.isSystemWorkspace {
                result.skippedReasonsByWorkspaceID[workspaceID] = "System workspaces cannot be deleted."
                continue
            }

            #if DEBUG
                await workspaceDeleteWillExecuteHandlerForTesting?(workspaceID)
            #endif
            // Confirmation authorizes deleting these identities, including their latest
            // saved history. Closing a window can publish a final save or update Default;
            // those revisions must not invalidate the user's deletion. The authority
            // captures current revisions under its mutation lock. Automatic cleanup
            // still requires the exact reviewed catalog and workspace revisions.
            let outcome = await domainWorkspaceAuthorityClient.delete(
                workspaceID: workspaceID,
                expectedCatalogRevision: closeOpenWorkspaces ? nil : snapshot.catalogRevision,
                expectedWorkspaceRevision: closeOpenWorkspaces ? nil : authoritative.revisions.workingRevision
            )
            if Self.isSuccessfulDomainOutcome(outcome) {
                result.deletedWorkspaceIDs.append(workspaceID)
                if let warning = Self.artifactCleanupWarning(from: outcome) {
                    result.artifactCleanupWarningsByWorkspaceID[workspaceID] = warning
                }
                snapshot = await domainWorkspaceAuthorityClient.snapshot()
                snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0)
                })
            } else if outcome.errorCode == .workspaceUnavailable {
                result.alreadyAbsentWorkspaceIDs.append(workspaceID)
                snapshot = await domainWorkspaceAuthorityClient.snapshot()
                snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0)
                })
            } else {
                result.failedReasonsByWorkspaceID[workspaceID] = Self.deleteFailureReason(from: outcome)
                snapshot = await domainWorkspaceAuthorityClient.snapshot()
                snapshotsByID = Dictionary(uniqueKeysWithValues: snapshot.workspaces.map {
                    ($0.document.workspaceID, $0)
                })
            }
        }
        reloadWorkspacesFromDisk()
        return result
    }

    private static func leakedTestFixtureIdentity(
        _ metadata: DomainWorkspaceMetadata
    ) -> WorkspaceLeakedTestFixtureIdentity.Match? {
        WorkspaceLeakedTestFixtureIdentity.match(
            isEphemeral: metadata.isEphemeral,
            name: metadata.name,
            repoPaths: metadata.repoPaths
        )
    }

    private static func isLeakedTestFixture(_ metadata: DomainWorkspaceMetadata) -> Bool {
        leakedTestFixtureIdentity(metadata) != nil
    }

    private static func isLeakedTestFixture(_ workspace: WorkspaceModel) -> Bool {
        WorkspaceLeakedTestFixtureIdentity.matches(
            isEphemeral: workspace.isEphemeral,
            name: workspace.name,
            repoPaths: workspace.repoPaths
        )
    }

    private static func localEphemeralDeletionBlockReason(
        _ workspace: WorkspaceModel
    ) -> String? {
        guard workspace.isEphemeral else { return "Workspace is not a local temporary workspace." }
        if workspace.isSystemWorkspace {
            return "System workspaces cannot be deleted."
        }
        return nil
    }

    private static func artifactCleanupWarning(from outcome: DomainCommandOutcome) -> String? {
        let prefix = "artifact_cleanup_incomplete:"
        guard let diagnostic = outcome.diagnostic,
              diagnostic.hasPrefix(prefix)
        else { return nil }
        return String(diagnostic.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    private static func deleteFailureReason(from outcome: DomainCommandOutcome) -> String {
        if outcome.errorCode == .stateConflict {
            return "Workspace changed after review, possibly due to window or agent activity. Review and retry."
        }
        return outcome.diagnostic
            ?? outcome.errorCode?.rawValue
            ?? "Workspace deletion failed."
    }

    func deleteWorkspace(_ workspace: WorkspaceModel) {
        Task { @MainActor [weak self] in
            _ = await self?.deleteWorkspaceAsync(workspace)
        }
    }

    @discardableResult
    func deleteWorkspaceAsync(_ workspace: WorkspaceModel) async -> Bool {
        let deletionClaim = workspaceActivityCoordinator.claimDeletion(workspaceIDs: [workspace.id])
        guard deletionClaim.lease.workspaceIDs.contains(workspace.id) else { return false }
        defer { workspaceActivityCoordinator.releaseDeletion(deletionClaim.lease) }

        if let domainWorkspaceAuthorityClient {
            let snapshot = await domainWorkspaceAuthorityClient.snapshot()
            guard let authoritative = snapshot.workspaces.first(where: {
                $0.document.workspaceID == workspace.id
            }) else {
                guard Self.localEphemeralDeletionBlockReason(workspace) == nil else {
                    return false
                }
                await finalizeWorkspaceDeletion(
                    workspace,
                    workspaceDirectory: workspaceDirectory(for: workspace),
                    saveLegacyIndex: false,
                    cleanupLocalArtifacts: true
                )
                return true
            }
            let metadata = authoritative.document.metadata
            guard !metadata.isSystemWorkspace else { return false }

            let outcome = await domainWorkspaceAuthorityClient.delete(
                workspaceID: workspace.id,
                expectedCatalogRevision: snapshot.catalogRevision,
                expectedWorkspaceRevision: authoritative.revisions.workingRevision
            )
            applyDomainAuthorityOutcome(outcome, workspaceID: workspace.id)
            guard Self.isSuccessfulDomainOutcome(outcome) else {
                reportDomainAuthorityIssue(outcome, operation: "delete_workspace")
                return false
            }
            await finalizeWorkspaceDeletion(
                workspace,
                workspaceDirectory: authoritative.document.fileURL.deletingLastPathComponent(),
                saveLegacyIndex: false
            )
            return true
        }
        await finalizeWorkspaceDeletion(
            workspace,
            workspaceDirectory: workspaceDirectory(for: workspace),
            saveLegacyIndex: true
        )
        return true
    }

    private func finalizeWorkspaceDeletion(
        _ workspace: WorkspaceModel,
        workspaceDirectory: URL,
        saveLegacyIndex: Bool,
        cleanupLocalArtifacts: Bool = false
    ) async {
        workspaces.removeAll { $0.id == workspace.id }
        invalidateDomainReadRegistration(for: workspace.id)
        domainWorkspaceRevisionsByID.removeValue(forKey: workspace.id)
        domainWorkspaceDigestsByID.removeValue(forKey: workspace.id)
        invalidateFullDocumentAdoption(workspaceID: workspace.id)
        domainWorkspaceFileURLsByID.removeValue(forKey: workspace.id)
        forgetWorkingPublicationTracking(workspaceID: workspace.id)
        workspaceRenameIntentByID.removeValue(forKey: workspace.id)
        workspaceRenamePriorNamesByID.removeValue(forKey: workspace.id)
        workspaceHiddenIntentByID.removeValue(forKey: workspace.id)
        workspaceColorIntentByID.removeValue(forKey: workspace.id)
        failedWorkspaceColorByID.removeValue(forKey: workspace.id)
        workspaceColorPriorIDsByID.removeValue(forKey: workspace.id)
        removeConsolidatedRestoreTracking(workspaceID: workspace.id)
        if activeWorkspaceID == workspace.id {
            setActiveWorkspaceID(nil)
        }
        if saveLegacyIndex || cleanupLocalArtifacts {
            await Task.detached(priority: .utility) {
                await GitDiffDataMaintenance.shared.deleteAllGitData(workspaceDirectory: workspaceDirectory)
                if workspace.customStoragePath == nil,
                   FileManager.default.fileExists(atPath: workspaceDirectory.path)
                {
                    try? FileManager.default.removeItem(at: workspaceDirectory)
                }
            }.value
        }
        if saveLegacyIndex {
            await rebuildAndSaveIndexAsync()
            await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
        }
        NotificationCenter.default.post(
            name: .workspaceListDidChange,
            object: nil,
            userInfo: ["managerID": instanceID]
        )
    }

    func renameWorkspace(_ workspace: WorkspaceModel, newName: String) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }
        let finalName = newName.trimmingCharacters(in: .whitespaces)
        guard !finalName.isEmpty else { return }

        let previousName = workspaces[index].name
        // Check before publishing an optimistic name that would bypass the sibling veto.
        let current = workspaces[index]
        if previousName != finalName, !current.isEphemeral, current.customStoragePath == nil,
           !DomainWorkspaceStoragePath.permitsRename(
               id: current.id, name: previousName, to: finalName,
               document: current.registeredDocumentURL ?? workspaceFileURL(for: current)
           )
        {
            return
        }
        let intentDateModified = Date()
        workspaces[index].name = finalName
        workspaces[index].dateModified = intentDateModified
        invalidateWorkspaceLocationLabels(workspaceID: workspace.id, previousName: previousName, name: finalName)

        let workspaceID = workspace.id
        guard !workspaces[index].isEphemeral else {
            workspaceRenameIntentByID.removeValue(forKey: workspaceID)
            workspaceRenamePriorNamesByID.removeValue(forKey: workspaceID)
            return
        }

        let intentID = UUID()
        let priorNames = (workspaceRenameIntentByID[workspaceID] == nil ? [] : workspaceRenamePriorNamesByID[workspaceID] ?? [])
            .union([previousName])
        let compatibleNames = priorNames.union([finalName])
        workspaceRenameIntentByID[workspaceID] = intentID
        workspaceRenamePriorNamesByID[workspaceID] = compatibleNames

        let savePredecessors = ownTrackedSaveTasks(workspaceID: workspaceID)
        let metadataTaskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.inFlightMetadataPatchTasksByWorkspaceID[workspaceID]?.removeValue(forKey: metadataTaskID)
                if self?.inFlightMetadataPatchTasksByWorkspaceID[workspaceID]?.isEmpty == true {
                    self?.inFlightMetadataPatchTasksByWorkspaceID.removeValue(forKey: workspaceID)
                }
            }
            for predecessor in savePredecessors {
                await predecessor.value
            }
            guard let self, workspaceRenameIntentByID[workspaceID] == intentID else { return }
            defer {
                if workspaceRenameIntentByID[workspaceID] == intentID {
                    workspaceRenameIntentByID.removeValue(forKey: workspaceID)
                    workspaceRenamePriorNamesByID.removeValue(forKey: workspaceID)
                }
            }
            do {
                if domainWorkspaceAuthorityClient != nil {
                    let patch = DomainWorkspaceMetadataPatch(
                        name: .set(finalName),
                        dateModified: .set(intentDateModified),
                        expectedCompatibleNames: Array(compatibleNames)
                    )
                    _ = try await persistWorkspaceMetadataPatchThroughDomainAuthority(
                        workspaceID: workspaceID,
                        patch: patch,
                        source: .renameWorkspace
                    )
                } else {
                    guard var workspaceToSave = workspaces.first(where: { $0.id == workspaceID }) else { return }
                    workspaceToSave.name = finalName
                    workspaceToSave.dateModified = max(workspaceToSave.dateModified, intentDateModified)
                    let finalURL = try await saveWorkspaceToFileAsync(workspaceToSave, source: .renameWorkspace)
                    await workspaceDiskWriter.flush(url: finalURL)
                    await rebuildAndSaveIndexAsync()
                    await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
                }
                NotificationCenter.default.post(
                    name: .workspaceListDidChange,
                    object: nil,
                    userInfo: ["managerID": instanceID]
                )
            } catch {
                print("Error saving renamed workspace: \(error)")
            }
        }
        inFlightMetadataPatchTasksByWorkspaceID[workspaceID, default: [:]][metadataTaskID] = task
    }

    func setWorkspaceHidden(_ workspace: WorkspaceModel, hidden: Bool) {
        let current = self.workspace(withID: workspace.id) ?? workspace
        if !hidden,
           current.consolidatedIntoWorkspaceID != nil || pendingConsolidatedRestoreIDs.contains(current.id)
        {
            // The manager owns restore routing. Views and MCP callers can keep using the ordinary
            // hidden-state API without duplicating consolidation lifecycle policy.
            guard !activeConsolidatedRestoreIDs.contains(current.id) else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      let latest = self.workspace(withID: current.id)
                else { return }
                do {
                    _ = try await setWorkspaceHiddenFromSnapshot(latest, hidden: false)
                } catch {
                    print("Error restoring consolidated workspace: \(error)")
                }
            }
            return
        }
        setOrdinaryWorkspaceHidden(current, hidden: hidden)
    }

    /// Preserves the predecessor optimistic hidden-state flow for ordinary UI mutations.
    private func setOrdinaryWorkspaceHidden(_ workspace: WorkspaceModel, hidden: Bool) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }) else { return }
        let lifecycle = workspaces[index].consolidatedIntoWorkspaceID
        let intentDateModified = Date()
        workspaces[index].isHiddenInMenus = hidden
        workspaces[index].dateModified = intentDateModified

        let workspaceID = workspace.id
        guard !workspaces[index].isEphemeral else {
            workspaceHiddenIntentByID.removeValue(forKey: workspaceID)
            return
        }

        let intentID = UUID()
        workspaceHiddenIntentByID[workspaceID] = intentID
        let savePredecessors = ownTrackedSaveTasks(workspaceID: workspaceID)
        let metadataTaskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.inFlightMetadataPatchTasksByWorkspaceID[workspaceID]?.removeValue(forKey: metadataTaskID)
                if self?.inFlightMetadataPatchTasksByWorkspaceID[workspaceID]?.isEmpty == true {
                    self?.inFlightMetadataPatchTasksByWorkspaceID.removeValue(forKey: workspaceID)
                }
            }
            for predecessor in savePredecessors {
                await predecessor.value
            }
            guard let self, workspaceHiddenIntentByID[workspaceID] == intentID else { return }
            defer {
                if workspaceHiddenIntentByID[workspaceID] == intentID {
                    workspaceHiddenIntentByID.removeValue(forKey: workspaceID)
                }
            }
            do {
                if domainWorkspaceAuthorityClient != nil {
                    guard !pendingConsolidatedRestoreIDs.contains(workspaceID) else { return }
                    let patch = DomainWorkspaceMetadataPatch(
                        isHiddenInMenus: .set(hidden),
                        dateModified: .set(intentDateModified),
                        rejectConsolidatedRecoveryCopy: !hidden,
                        expectedConsolidatedIntoWorkspaceID: .set(lifecycle)
                    )
                    _ = try await persistWorkspaceMetadataPatchThroughDomainAuthority(
                        workspaceID: workspaceID,
                        patch: patch,
                        source: .setWorkspaceHidden
                    )
                } else {
                    guard var workspaceToSave = workspaces.first(where: { $0.id == workspaceID }),
                          workspaceToSave.consolidatedIntoWorkspaceID == lifecycle,
                          hidden || workspaceToSave.consolidatedIntoWorkspaceID == nil
                    else { return }
                    workspaceToSave.isHiddenInMenus = hidden
                    workspaceToSave.dateModified = max(workspaceToSave.dateModified, intentDateModified)
                    let finalURL = try await saveWorkspaceToFileAsync(workspaceToSave, source: .setWorkspaceHidden)
                    await workspaceDiskWriter.flush(url: finalURL)
                    await rebuildAndSaveIndexAsync()
                    await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
                }
                NotificationCenter.default.post(
                    name: .workspaceListDidChange,
                    object: nil,
                    userInfo: ["managerID": instanceID]
                )
            } catch {
                print("Error saving hidden state for workspace: \(error)")
            }
        }
        inFlightMetadataPatchTasksByWorkspaceID[workspaceID, default: [:]][metadataTaskID] = task
    }

    /// Sets or clears (`nil`) a workspace's colour. Mirrors the optimistic hidden-state flow: memory
    /// first, then an atomic metadata patch and cross-window update. Ephemeral workspaces keep the
    /// colour in memory only; System workspaces and consolidated recovery copies are never coloured.
    func setWorkspaceColor(_ workspace: WorkspaceModel, color: WorkspaceColor?) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspace.id }),
              workspaces[index].acceptsWorkspaceColor
        else { return }
        let colorID = color?.rawValue
        let workspaceID = workspace.id
        let previousColorID = workspaces[index].color
        let hasPendingChoice = workspaceColorIntentByID[workspaceID] != nil
        // Choosing the shown colour again still replaces a pending save of a different choice.
        let fileURL = workspaceFileURL(for: workspaces[index])
        let fence = ownSaveFenceByWorkspaceID[workspaceID, default: 0]
        let failed = failedWorkspaceColorByID.removeValue(forKey: workspaceID).flatMap { failed in
            failed.fileURL == fileURL && failed.workspaceFence == fence && failed.colorID == previousColorID ? failed : nil
        }
        guard previousColorID != colorID || hasPendingChoice || failed != nil else { return }
        let intentDateModified = Date()
        workspaces[index].color = colorID
        workspaces[index].dateModified = intentDateModified
        guard !workspaces[index].isEphemeral else {
            // A memory-only choice also replaces a pending save of an earlier choice.
            workspaceColorIntentByID.removeValue(forKey: workspaceID)
            workspaceColorPriorIDsByID.removeValue(forKey: workspaceID)
            return
        }

        let intentID = UUID()
        let priorColorIDs = (workspaceColorPriorIDsByID[workspaceID] ?? failed?.compatibleColorIDs ?? [])
            .union([previousColorID])
        let compatibleColorIDs = priorColorIDs.union([colorID])
        workspaceColorIntentByID[workspaceID] = intentID
        workspaceColorPriorIDsByID[workspaceID] = compatibleColorIDs
        let authorityCreation = pendingPersistentWorkspaceCreationsByWorkspaceID[workspaceID]
        let legacyCreation = workspaceCreationTasksByID[workspaceID]
        let savePredecessors = ownTrackedSaveTasks(workspaceID: workspaceID)
        let metadataTaskID = UUID()

        let task = Task { @MainActor [weak self] in
            defer {
                self?.inFlightMetadataPatchTasksByWorkspaceID[workspaceID]?.removeValue(forKey: metadataTaskID)
                if self?.inFlightMetadataPatchTasksByWorkspaceID[workspaceID]?.isEmpty == true {
                    self?.inFlightMetadataPatchTasksByWorkspaceID.removeValue(forKey: workspaceID)
                }
            }
            for predecessor in savePredecessors {
                await predecessor.value
            }
            guard let self, workspaceColorIntentByID[workspaceID] == intentID else { return }
            defer {
                if workspaceColorIntentByID[workspaceID] == intentID {
                    workspaceColorIntentByID.removeValue(forKey: workspaceID)
                    workspaceColorPriorIDsByID.removeValue(forKey: workspaceID)
                }
            }
            do {
                await legacyCreation?.value
                _ = try await authorityCreation?.publishedWorkspace()
                guard workspaceColorIntentByID[workspaceID] == intentID else { return }
                if domainWorkspaceAuthorityClient != nil {
                    let patch = DomainWorkspaceMetadataPatch(
                        color: .set(colorID),
                        dateModified: .set(intentDateModified),
                        rejectSystemWorkspace: true,
                        rejectConsolidatedRecoveryCopy: true,
                        expectedCompatibleColors: Array(compatibleColorIDs)
                    )
                    _ = try await persistWorkspaceMetadataPatchThroughDomainAuthority(
                        workspaceID: workspaceID,
                        patch: patch,
                        source: .setWorkspaceColor
                    )
                } else {
                    guard let index = workspaceIndex(for: workspaceID) else { return }
                    var workspaceToSave = workspaces[index]
                    guard workspaceToSave.acceptsWorkspaceColor,
                          priorColorIDs.contains(workspaceToSave.color) || workspaceToSave.color == colorID
                    else { return }
                    workspaceToSave.color = colorID
                    workspaceToSave.dateModified = max(workspaceToSave.dateModified, intentDateModified)
                    if workspaces[index] != workspaceToSave { workspaces[index] = workspaceToSave }
                    let finalURL = try await saveWorkspaceToFileAsync(workspaceToSave, source: .setWorkspaceColor)
                    await workspaceDiskWriter.flush(url: finalURL)
                    try await verifyLegacyWorkspaceColor(workspaceID: workspaceID, colorID: colorID, fileURL: finalURL)
                }
                NotificationCenter.default.post(
                    name: .workspaceListDidChange,
                    object: nil,
                    userInfo: ["managerID": instanceID]
                )
            } catch let failure as WorkspacePersistenceFailure where failure.category == .cancelled {
                // The intent was superseded or no longer applies.
            } catch {
                if workspaceColorIntentByID[workspaceID] == intentID {
                    failedWorkspaceColorByID[workspaceID] = WorkspaceColorRetryWitness(
                        colorID: colorID, compatibleColorIDs: compatibleColorIDs, fileURL: fileURL, workspaceFence: fence
                    )
                }
                print("Error saving color for workspace: \(error)")
            }
        }
        inFlightMetadataPatchTasksByWorkspaceID[workspaceID, default: [:]][metadataTaskID] = task
    }

    private func verifyLegacyWorkspaceColor(workspaceID: UUID, colorID: String?, fileURL: URL) async throws {
        // A coalesced legacy write can be replaced by a later payload before the flush.
        let persisted = try await Task.detached {
            let model = try JSONDecoder().decode(WorkspaceModel.self, from: Data(contentsOf: fileURL))
            return model.id == workspaceID && model.color == colorID
        }.value
        guard persisted else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
    }

    func colorableWorkspace(withID id: UUID?) -> WorkspaceModel? {
        guard let workspace = workspace(withID: id), workspace.acceptsWorkspaceColor else { return nil }
        return workspace
    }

    /// A menu belongs to one activation, even if the user switches back to the same workspace.
    func activeWorkspaceColorAction(for workspaceID: UUID) -> ((WorkspaceColor?) -> Void)? {
        guard activeWorkspaceID == workspaceID, colorableWorkspace(withID: workspaceID) != nil else { return nil }
        return { [weak self, workspaceColorMenuGeneration] color in
            guard let self, !isPreparingForWindowClose, self.workspaceColorMenuGeneration == workspaceColorMenuGeneration,
                  activeWorkspaceID == workspaceID, let workspace = colorableWorkspace(withID: workspaceID)
            else { return }
            setWorkspaceColor(workspace, color: color)
        }
    }

    func validateConsolidationLifecycle(_ workspace: WorkspaceModel) throws {
        guard !pendingConsolidatedRestoreIDs.contains(workspace.id),
              let current = self.workspace(withID: workspace.id),
              current.consolidatedIntoWorkspaceID == workspace.consolidatedIntoWorkspaceID
        else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Workspace restoration state changed before its hidden state could be saved."]
            )
        }
    }

    /// The non-mutating half of `pollAndSaveStateWithOutcomeAsync`'s admission gates: every
    /// deterministic refusal a caller can check before the real save re-fences it. A passing answer
    /// is not a write guarantee; the write path still re-checks these conditions during capture.
    /// Must stay in sync with the admission sequence inside `pollAndSaveStateWithOutcomeAsync`.
    func canAdmitLifecycleWorkspaceSave(workspaceID: UUID) -> Bool {
        guard let workspace = workspace(withID: workspaceID) else { return false }
        guard !workspace.isEphemeral else { return true }
        guard !agentAdmissionRecoveryOwnsWorkspace(workspaceID) else { return false }
        #if DEBUG
            if let workspacePersistenceOutcomeOverrideForTesting {
                return workspacePersistenceOutcomeOverrideForTesting.acceptedForLifecycleAdmission
            }
        #endif
        return !pendingConsolidatedRestoreIDs.contains(workspaceID)
    }

    /// On success, returns the latest in-memory workspace. Concurrent changes may be newer than the
    /// document this call saved.
    func setWorkspaceHiddenFromSnapshot(_ workspace: WorkspaceModel, hidden: Bool) async throws -> WorkspaceModel {
        var current = self.workspace(withID: workspace.id)
        var isAuthorityIncompleteRestore = authorityIncompleteConsolidatedRestoreIDs.contains(workspace.id)
        let isDirtyAuthorityCandidate = domainWorkspaceRevisionsByID[workspace.id]?.dirtyRevision != nil
        if isAuthorityIncompleteRestore
            || (current?.consolidatedIntoWorkspaceID == nil && isDirtyAuthorityCandidate)
        {
            switch await refreshAuthorityConsolidatedRestoreClassification(workspaceID: workspace.id) {
            case let .incomplete(authoritativeState):
                isAuthorityIncompleteRestore = true
                domainWorkspaceFileURLsByID[workspace.id] = authoritativeState.fileURL
                applyDomainAuthorityBaseline(
                    workspaceID: workspace.id,
                    revisions: authoritativeState.revisions,
                    digest: authoritativeState.contentDigest,
                    health: authoritativeState.health,
                    catalogRevision: authoritativeState.catalogRevision
                )
                if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) {
                    workspaces[index] = authoritativeState.workspace
                } else {
                    workspaces.append(authoritativeState.workspace)
                }
                invalidateFullDocumentAdoption(workspaceID: workspace.id)
                adoptFullDocumentBaseline(
                    workspaceID: workspace.id,
                    revisions: authoritativeState.revisions,
                    digest: authoritativeState.contentDigest,
                    fileURL: authoritativeState.fileURL
                )
            case .clear:
                isAuthorityIncompleteRestore = false
            case .retired:
                throw NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 11,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Workspace retirement changed while restoration was being prepared. Retry after the workspace list refreshes."
                    ]
                )
            case .unowned, .unavailable, .stale:
                throw NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 12,
                    userInfo: [NSLocalizedDescriptionKey: "Workspace restoration state could not be verified. Retry after the workspace list refreshes."]
                )
            }
            current = self.workspace(withID: workspace.id)
        }

        if !hidden {
            guard let current,
                  current.consolidatedIntoWorkspaceID == workspace.consolidatedIntoWorkspaceID
            else {
                throw NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 13,
                    userInfo: [NSLocalizedDescriptionKey: "Workspace restoration state changed before its hidden state could be saved."]
                )
            }
        }

        let isConsolidatedRestore = !hidden
            && (
                current?.consolidatedIntoWorkspaceID != nil
                    || isAuthorityIncompleteRestore
            )
        guard isConsolidatedRestore else {
            // Keep ordinary MCP hide/unhide on its established tolerant snapshot path. Exact
            // model equality and fail-closed CAS are feature-owned only by consolidation
            // restoration; only its lifecycle marker is fenced here.
            guard let current else {
                throw NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 13,
                    userInfo: [NSLocalizedDescriptionKey: "Workspace restoration state changed before its hidden state could be saved."]
                )
            }
            if hidden, current.consolidatedIntoWorkspaceID != nil {
                return current
            }
            try validateConsolidationLifecycle(workspace)
            var updated = current
            updated.isHiddenInMenus = hidden
            updated.dateModified = Date()

            if let index = workspaces.firstIndex(where: { $0.id == updated.id }) {
                workspaces[index].isHiddenInMenus = hidden
                workspaces[index].dateModified = updated.dateModified
            } else {
                workspaces.append(updated)
            }

            // Same intent tracking as the UI setter, routed through atomic metadata patch when authority-backed.
            let intentID = UUID()
            workspaceHiddenIntentByID[updated.id] = intentID
            defer {
                if workspaceHiddenIntentByID[updated.id] == intentID {
                    workspaceHiddenIntentByID.removeValue(forKey: updated.id)
                }
            }
            if domainWorkspaceAuthorityClient != nil, !updated.isEphemeral {
                let patch = DomainWorkspaceMetadataPatch(
                    isHiddenInMenus: .set(hidden),
                    dateModified: .set(updated.dateModified),
                    rejectConsolidatedRecoveryCopy: !hidden,
                    expectedConsolidatedIntoWorkspaceID: .set(current.consolidatedIntoWorkspaceID)
                )
                _ = try await persistWorkspaceMetadataPatchThroughDomainAuthority(
                    workspaceID: updated.id,
                    patch: patch,
                    source: .setWorkspaceHiddenFromSnapshot
                )
            } else {
                let finalURL = try await saveWorkspaceToFileAsync(
                    updated,
                    source: .setWorkspaceHiddenFromSnapshot
                )
                await workspaceDiskWriter.flush(url: finalURL)
                await rebuildAndSaveIndexAsync()
                await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
            }

            NotificationCenter.default.post(
                name: .workspaceListDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
            return self.workspace(withID: updated.id) ?? updated
        }

        guard !activeConsolidatedRestoreIDs.contains(workspace.id) else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "Workspace restoration is already in progress."]
            )
        }
        guard let current,
              let index = workspaces.firstIndex(where: { $0.id == current.id }),
              workspaces[index] == current
        else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 9,
                userInfo: [NSLocalizedDescriptionKey: "Workspace changed before its hidden state could be saved."]
            )
        }

        let original = current
        let isExactWorkingResume = isAuthorityIncompleteRestore
            && current.consolidatedIntoWorkspaceID == nil
        var updated = current
        if !isExactWorkingResume {
            updated.isHiddenInMenus = false
            updated.consolidatedIntoWorkspaceID = nil
            updated.dateModified = Date()
        }

        cancelAuthorityRestoreClassification()
        activeConsolidatedRestoreIDs.insert(updated.id)
        publishPendingConsolidatedRestoreIDs()
        defer {
            activeConsolidatedRestoreIDs.remove(updated.id)
            publishPendingConsolidatedRestoreIDs()
        }
        workspaces[index] = updated

        do {
            let finalURL = try await saveWorkspaceToFileAsync(
                updated,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: false,
                source: .consolidatedWorkspaceRestore
            )
            await workspaceDiskWriter.flush(url: finalURL)

            if domainWorkspaceAuthorityClient != nil {
                switch await refreshAuthorityConsolidatedRestoreClassification(
                    workspaceID: updated.id
                ) {
                case .clear:
                    break
                case .unowned, .retired, .incomplete, .unavailable, .stale:
                    cancelAuthorityRestoreClassification()
                    authorityIncompleteConsolidatedRestoreIDs.insert(updated.id)
                    publishPendingConsolidatedRestoreIDs()
                }
            } else {
                await rebuildAndSaveIndexAsync()
                await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
                authorityIncompleteConsolidatedRestoreIDs.remove(updated.id)
                publishPendingConsolidatedRestoreIDs()
            }
            NotificationCenter.default.post(
                name: .workspaceListDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
            return updated
        } catch {
            if domainWorkspaceAuthorityClient != nil {
                let reconciled = await reconcileAuthorityAfterFailedSave()
                if reconciled {
                    _ = await refreshAuthorityConsolidatedRestoreClassification(
                        workspaceID: original.id
                    )
                }
            } else if let rollbackIndex = workspaceIndex(for: original.id),
                      workspaces[rollbackIndex] == updated
            {
                workspaces[rollbackIndex] = original
            }
            throw error
        }
    }

    func applyWorkspaceHiddenStateInMemory(
        workspaceID: UUID,
        hidden: Bool,
        consolidatedIntoWorkspaceID: UUID?,
        dateModified: Date
    ) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        guard workspaces[index].consolidatedIntoWorkspaceID == consolidatedIntoWorkspaceID else { return }
        workspaces[index].isHiddenInMenus = hidden
        workspaces[index].dateModified = dateModified
    }

    // MARK: - FOLDER LOAD

    nonisolated static func loadableRepoPaths(for workspace: WorkspaceModel) -> [String] {
        guard workspace.isSystemWorkspace == false else { return [] }
        return workspace.repoPaths
    }

    struct WorkspaceRootLoadRequest {
        let rootIndex: Int
        let canonicalPath: String
        let rootName: String
    }

    /// After three catch-up passes, let the existing keep-fresh listener finish in the
    /// background. Continuous catalog churn must not hold workspace hydration forever.
    nonisolated static let maxSearchIndexConvergenceRebuilds = 3
    private nonisolated static var maxConcurrentWorkspaceRootLoads: Int {
        3
    }

    nonisolated static func boundedWorkspaceRootLoadLimit(forRootCount rootCount: Int) -> Int {
        guard rootCount > 0 else { return 0 }
        return min(rootCount, maxConcurrentWorkspaceRootLoads)
    }

    func beginWorkspaceHydration(for workspace: WorkspaceModel) -> UInt64 {
        let generation = advanceWorkspaceHydrationGeneration()
        cancelPostCatalogRootWorkTasks()
        setWorkspaceSearchReadinessState(.activating(workspaceID: workspace.id, generation: generation))
        return generation
    }

    func invalidateWorkspaceSearchReadiness() {
        advanceWorkspaceHydrationGeneration()
        setWorkspaceSearchReadinessState(.idle)
        cancelPostCatalogRootWorkTasks()
    }

    @discardableResult
    func advanceWorkspaceHydrationGeneration() -> UInt64 {
        workspaceSearchReadinessFence.publish(nil)
        workspaceHydrationGeneration &+= 1
        #if DEBUG
            workspaceHydrationGenerationDidAdvanceHandlerForTesting?()
        #endif
        return workspaceHydrationGeneration
    }

    func isHydrationGenerationCurrent(_ generation: UInt64, workspaceID: UUID?) -> Bool {
        workspaceHydrationGeneration == generation && activeWorkspaceID == workspaceID && returnToEmptyAfterSwitchCancellationOperationID == nil
    }

    private func cancelPostCatalogRootWorkTasks(generation: UInt64? = nil) {
        let keys: [UInt64] = if let generation {
            [generation]
        } else {
            Array(postCatalogRootWorkTasks.keys)
        }
        for key in keys {
            let tasks = postCatalogRootWorkTasks.removeValue(forKey: key) ?? []
            for task in tasks {
                task.cancel()
            }
        }
    }

    func refreshAfterCheckoutMutation(rootPath: String) async -> WorkspaceCheckoutRefreshResult {
        await checkoutRefreshService.refreshAfterCheckoutMutation(rootPath: rootPath)
    }

    private func schedulePostCatalogRootWork(
        for rootRecord: WorkspaceRootRecord,
        workspace: WorkspaceModel,
        generation: UInt64
    ) {
        let task: Task<WorkspaceRootLoadFailure?, Never> = Task { @MainActor [weak self] in
            guard let self,
                  isHydrationGenerationCurrent(generation, workspaceID: workspace.id) else { return nil }
            do {
                try await fileManager.performPostCatalogRootWork(
                    for: rootRecord,
                    workspace: workspace,
                    rootKind: .user
                )
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                guard isHydrationGenerationCurrent(generation, workspaceID: workspace.id) else { return nil }
                return WorkspaceRootLoadFailure(
                    rootPath: rootRecord.standardizedFullPath,
                    kind: rootRecord.kind,
                    errorDescription: error.localizedDescription
                )
            }
        }
        postCatalogRootWorkTasks[generation, default: []].append(task)
    }

    private func awaitPostCatalogRootWorkFailures(generation: UInt64) async -> [WorkspaceRootLoadFailure] {
        let tasks = postCatalogRootWorkTasks.removeValue(forKey: generation) ?? []
        var failures: [WorkspaceRootLoadFailure] = []
        failures.reserveCapacity(tasks.count)
        for task in tasks {
            if let failure = await task.value {
                failures.append(failure)
            }
        }
        return failures
    }

    func loadWorkspaceFolders(
        for workspace: WorkspaceModel,
        hydrationGeneration: UInt64,
        skipSecurityScope: Bool = false,
        gitDataRootLoadMode: GitDataRootLoadMode = .inline,
        initialUnloadMode: WorkspaceFolderInitialUnloadMode = .perform,
        onInitialRootUnloadCompleted: (() -> Void)? = nil,
        onAllPrimaryRootsVisible: (() -> Void)? = nil
    ) async {
        logWorkspaceSwitch("loadWorkspaceFolders BEGIN workspace=\"\(workspace.name)\" skipSecurityScope=\(skipSecurityScope) gitDataRootLoadMode=\(gitDataRootLoadMode)")
        #if DEBUG
            let loadWorkspaceFoldersStartMS = restorePerfRecorder.timestampMSIfEnabled()
            debugRecordLoadWorkspaceFoldersStart(for: workspace)
            restorePerfRecorder.event(
                "workspaceSwitch.loadWorkspaceFolders.begin",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "workspaceName": workspace.name,
                    "userRoots": "\(Self.loadableRepoPaths(for: workspace).count)",
                    "skipSecurityScope": "\(skipSecurityScope)",
                    "gitDataRootLoadMode": "\(gitDataRootLoadMode)"
                ], uniquingKeysWith: { _, new in new })
            )
        #endif
        guard !Task.isCancelled,
              isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id)
        else { return }
        switch initialUnloadMode {
        case .perform:
            #if DEBUG
                let initialUnloadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            await fileManager.detachAllRootFolderPresentations()
            onInitialRootUnloadCompleted?()
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.initialUnload",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "mode": "performed",
                        "outcome": "completed",
                        "duration": initialUnloadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        case .skipPreviouslyCompleted:
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.initialUnload",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "mode": "skippedPreviouslyCompleted",
                        "outcome": "skipped",
                        "duration": "0.0ms"
                    ]
                )
            #endif
        }

        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        let pathsToLoad = Self.loadableRepoPaths(for: workspace)
        let rootLoadRequests = uniqueWorkspaceRootLoadRequests(for: pathsToLoad)
        let maxConcurrentLoads = Self.boundedWorkspaceRootLoadLimit(forRootCount: rootLoadRequests.count)
        var loadedRootCount = 0
        var failures: [WorkspaceRootLoadFailure] = []
        setWorkspaceSearchReadinessState(
            .loadingCatalog(
                workspaceID: workspace.id,
                generation: hydrationGeneration,
                loadedRootCount: loadedRootCount,
                expectedRootCount: rootLoadRequests.count,
                failures: failures
            )
        )
        logWorkspaceSwitch("loadWorkspaceFolders user roots BEGIN workspace=\"\(workspace.name)\" roots=\(rootLoadRequests.count) concurrency=\(maxConcurrentLoads)")
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.loadWorkspaceFolders.userRoots.begin",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "rootCount": "\(rootLoadRequests.count)",
                    "concurrency": "\(maxConcurrentLoads)"
                ], uniquingKeysWith: { _, new in new })
            )
        #endif
        #if DEBUG
            let hydrationBatchStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let hydrationResults = await hydrateWorkspaceUserRootsBounded(
            rootLoadRequests,
            workspace: workspace,
            hydrationGeneration: hydrationGeneration,
            maxConcurrentLoads: maxConcurrentLoads
        )
        #if DEBUG
            if let hydrationBatchStartMS {
                let hydrationCatalogDiagnostics = await fileManager.workspaceFileContextStore.catalogDiagnostics(rootScope: .visibleWorkspace)
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.userRoots.catalogHydration.end",
                    fields: debugWorkspaceOpenTraceFields().merging([
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "workspaceName": workspace.name,
                        "rootCount": "\(rootLoadRequests.count)",
                        "concurrency": "\(maxConcurrentLoads)",
                        "catalogGeneration": "\(hydrationCatalogDiagnostics.generation)",
                        "catalogRoots": "\(hydrationCatalogDiagnostics.rootCount)",
                        "catalogFolders": "\(hydrationCatalogDiagnostics.folderCount)",
                        "catalogFiles": "\(hydrationCatalogDiagnostics.fileCount)",
                        "duration": restorePerfRecorder.formatElapsedMS(since: hydrationBatchStartMS)
                    ], uniquingKeysWith: { _, new in new })
                )
            }
        #endif
        guard !Task.isCancelled,
              isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id)
        else {
            for presentation in hydrationResults.compactMap(\.presentation) {
                await fileManager.settleRootPresentation(presentation, attached: false)
            }
            return
        }
        #if DEBUG
            let rootAttachLoopStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let reorderChanged: Bool
        do {
            fileManager.beginRootShellProjectionChangeBatch()
            defer { fileManager.endRootShellProjectionChangeBatch() }
            for result in hydrationResults.sorted(by: { $0.request.rootIndex < $1.request.rootIndex }) {
                if result.wasCancelled {
                    continue
                }
                guard !Task.isCancelled, isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else {
                    if let presentation = result.presentation {
                        await fileManager.settleRootPresentation(presentation, attached: false)
                    }
                    continue
                }
                if let failure = result.failure {
                    failures.append(failure)
                }
                guard let presentation = result.presentation else {
                    setWorkspaceSearchReadinessState(
                        .loadingCatalog(
                            workspaceID: workspace.id,
                            generation: hydrationGeneration,
                            loadedRootCount: loadedRootCount,
                            expectedRootCount: rootLoadRequests.count,
                            failures: failures
                        )
                    )
                    continue
                }
                let rootRecord = presentation.root
                do {
                    #if DEBUG
                        let rootAttachStartMS = restorePerfRecorder.timestampMSIfEnabled()
                    #endif
                    try fileManager.attachRootShell(for: rootRecord, workspaceID: workspace.id)
                    loadedRootCount += 1
                    #if DEBUG
                        debugRecordRootShellAttach(
                            workspace: workspace,
                            rootRecord: rootRecord,
                            request: result.request,
                            attachedPrimaryRoots: loadedRootCount,
                            failureCount: failures.count,
                            attachDurationMS: rootAttachStartMS.map { restorePerfRecorder.elapsedMS(since: $0) },
                            outcome: "success"
                        )
                    #endif
                    setWorkspaceSearchReadinessState(
                        .loadingCatalog(
                            workspaceID: workspace.id,
                            generation: hydrationGeneration,
                            loadedRootCount: loadedRootCount,
                            expectedRootCount: rootLoadRequests.count,
                            failures: failures
                        )
                    )
                    schedulePostCatalogRootWork(for: rootRecord, workspace: workspace, generation: hydrationGeneration)
                    await fileManager.settleRootPresentation(presentation, attached: true)
                } catch {
                    failures.append(WorkspaceRootLoadFailure(
                        rootPath: result.request.canonicalPath,
                        kind: .primaryWorkspace,
                        errorDescription: String(describing: error)
                    ))
                    await fileManager.settleRootPresentation(presentation, attached: false)
                    #if DEBUG
                        debugRecordRootShellAttach(
                            workspace: workspace,
                            rootRecord: rootRecord,
                            request: result.request,
                            attachedPrimaryRoots: loadedRootCount,
                            failureCount: failures.count,
                            attachDurationMS: nil,
                            outcome: "error",
                            error: String(describing: error)
                        )
                    #endif
                }
            }
            guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
            reorderChanged = fileManager.reorderRootFolders(to: pathsToLoad)
        }
        let allPrimaryRootsVisibleSuccessfully = loadedRootCount == rootLoadRequests.count && failures.isEmpty
        #if DEBUG
            debugRecordAllPrimaryRootsVisible(
                workspace: workspace,
                hydrationGeneration: hydrationGeneration,
                attachedPrimaryRoots: loadedRootCount,
                expectedPrimaryRoots: rootLoadRequests.count,
                failureCount: failures.count,
                rootAttachLoopDurationMS: rootAttachLoopStartMS.map { restorePerfRecorder.elapsedMS(since: $0) },
                reorderChanged: reorderChanged
            )
        #endif

        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        if allPrimaryRootsVisibleSuccessfully, !Task.isCancelled {
            onAllPrimaryRootsVisible?()
        }
        #if DEBUG
            let postCatalogRootWorkTaskCount = postCatalogRootWorkTasks[hydrationGeneration]?.count ?? 0
            let postCatalogRootWorkStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let postCatalogRootWorkFailures = await awaitPostCatalogRootWorkFailures(generation: hydrationGeneration)
        failures.append(contentsOf: postCatalogRootWorkFailures)
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.loadWorkspaceFolders.postCatalogRootWorkAwait.end",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "generation": "\(hydrationGeneration)",
                    "taskCount": "\(postCatalogRootWorkTaskCount)",
                    "failureCount": "\(postCatalogRootWorkFailures.count)",
                    "duration": postCatalogRootWorkStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ], uniquingKeysWith: { _, new in new })
            )
        #endif
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        // Start listening for post-switch catalog changes without enqueuing a competing zero-debounce
        // rebuild: the explicit searchCatalogSnapshot + prepareIndex immediately below owns the initial build.
        await workspaceSearchService.startKeepingFresh(
            with: fileManager.workspaceFileContextStore,
            scheduleInitialRebuild: false,
            reuseActiveBinding: fileManager.runtimeViewportID != nil
        )
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        let searchCatalogRequirement: WorkspaceSearchCatalogAccessRequirement = .recordsAndPathIndexes
        #if DEBUG
            let searchIndexBuildStoreWorkBefore = await fileManager.workspaceFileContextStore.storeWorkDiagnosticsSnapshot()
            let searchIndexBuildSearchWorkBefore = await workspaceSearchService.workDiagnosticsSnapshot()
            let searchCatalogSnapshotStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        var snapshot = await fileManager.workspaceFileContextStore.searchCatalogSnapshot(
            rootScope: .visibleWorkspace,
            requirement: searchCatalogRequirement
        )
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        #if DEBUG
            let initialSearchCatalogSnapshotDurationMS = searchCatalogSnapshotStartMS.map { restorePerfRecorder.elapsedMS(since: $0) }
            if let initialSearchCatalogSnapshotDurationMS {
                restorePerfRecorder.event(
                    "workspaceSwitch.searchCatalogSnapshot.end",
                    fields: debugWorkspaceOpenTraceFields().merging([
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "generation": "\(hydrationGeneration)",
                        "catalogGeneration": "\(snapshot.generation)",
                        "catalogRoots": "\(snapshot.diagnostics.rootCount)",
                        "catalogFolders": "\(snapshot.diagnostics.folderCount)",
                        "catalogFiles": "\(snapshot.diagnostics.fileCount)",
                        "duration": restorePerfRecorder.formatMS(initialSearchCatalogSnapshotDurationMS)
                    ], uniquingKeysWith: { _, new in new })
                )
            }
        #endif
        setWorkspaceSearchReadinessState(
            .buildingIndexes(
                workspaceID: workspace.id,
                generation: hydrationGeneration,
                catalogGeneration: snapshot.generation,
                failures: failures
            )
        )
        let initialSearchSnapshot = snapshot
        #if DEBUG
            let searchIndexBuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var searchIndexRebuildCount = 1
            var totalSearchCatalogSnapshotDurationMS = initialSearchCatalogSnapshotDurationMS ?? 0
            var totalSearchIndexRebuildDurationMS: Double = 0
            var totalPathLookupWarmDurationMS: Double = 0
        #endif
        #if DEBUG
            async let indexedResult = debugRebuildSearchIndex(
                from: initialSearchSnapshot,
                workspace: workspace,
                hydrationGeneration: hydrationGeneration
            )
            async let warmedResult = debugWarmPathLookupIndexes(
                workspace: workspace,
                hydrationGeneration: hydrationGeneration,
                catalogGeneration: initialSearchSnapshot.generation
            )
            let initialIndexedResult = await indexedResult
            let initialWarmedResult = await warmedResult
            var indexGeneration = initialIndexedResult.generation
            if let duration = initialIndexedResult.durationMS {
                totalSearchIndexRebuildDurationMS += duration
            }
            if let duration = initialWarmedResult.durationMS {
                totalPathLookupWarmDurationMS += duration
            }
        #else
            async let indexedGeneration = workspaceSearchService.rebuildIndex(from: initialSearchSnapshot)
            async let warmedGeneration = fileManager.workspaceFileContextStore.warmPathLookupIndexes(rootScope: .visibleWorkspace)
            var indexGeneration = await indexedGeneration
            _ = await warmedGeneration
        #endif
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        var convergenceRebuilds = 0
        while true {
            let currentCatalogGeneration = await fileManager.workspaceFileContextStore.catalogGeneration(rootScope: .visibleWorkspace)
            guard !Task.isCancelled,
                  isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id)
            else { return }
            guard currentCatalogGeneration != indexGeneration else { break }
            guard convergenceRebuilds < Self.maxSearchIndexConvergenceRebuilds else { break }
            convergenceRebuilds += 1
            #if DEBUG
                let loopSearchCatalogSnapshotStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            snapshot = await fileManager.workspaceFileContextStore.searchCatalogSnapshot(
                rootScope: .visibleWorkspace,
                requirement: searchCatalogRequirement
            )
            guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
            #if DEBUG
                if let loopSearchCatalogSnapshotStartMS {
                    let duration = restorePerfRecorder.elapsedMS(since: loopSearchCatalogSnapshotStartMS)
                    totalSearchCatalogSnapshotDurationMS += duration
                    restorePerfRecorder.event(
                        "workspaceSwitch.searchCatalogSnapshot.end",
                        fields: debugWorkspaceOpenTraceFields().merging([
                            "workspaceID": restorePerfRecorder.shortID(workspace.id),
                            "generation": "\(hydrationGeneration)",
                            "catalogGeneration": "\(snapshot.generation)",
                            "catalogRoots": "\(snapshot.diagnostics.rootCount)",
                            "catalogFolders": "\(snapshot.diagnostics.folderCount)",
                            "catalogFiles": "\(snapshot.diagnostics.fileCount)",
                            "duration": restorePerfRecorder.formatMS(duration)
                        ], uniquingKeysWith: { _, new in new })
                    )
                }
            #endif
            #if DEBUG
                searchIndexRebuildCount += 1
            #endif
            setWorkspaceSearchReadinessState(
                .buildingIndexes(
                    workspaceID: workspace.id,
                    generation: hydrationGeneration,
                    catalogGeneration: snapshot.generation,
                    failures: failures
                )
            )
            #if DEBUG
                let rebuildResult = await debugRebuildSearchIndex(
                    from: snapshot,
                    workspace: workspace,
                    hydrationGeneration: hydrationGeneration
                )
                indexGeneration = rebuildResult.generation
                if let duration = rebuildResult.durationMS {
                    totalSearchIndexRebuildDurationMS += duration
                }
            #else
                indexGeneration = await workspaceSearchService.rebuildIndex(from: snapshot)
            #endif
            guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        }
        #if DEBUG
            let searchIndexBuildStoreWorkAfter = await fileManager.workspaceFileContextStore.storeWorkDiagnosticsSnapshot()
            let searchIndexBuildSearchWorkAfter = await workspaceSearchService.workDiagnosticsSnapshot()
            var fields = [
                "workspaceID": restorePerfRecorder.shortID(workspace.id),
                "generation": "\(hydrationGeneration)",
                "catalogGeneration": "\(snapshot.generation)",
                "indexedGeneration": "\(indexGeneration)",
                "catalogRoots": "\(snapshot.diagnostics.rootCount)",
                "catalogFolders": "\(snapshot.diagnostics.folderCount)",
                "catalogFiles": "\(snapshot.diagnostics.fileCount)",
                "rebuildCount": "\(searchIndexRebuildCount)",
                "convergenceRebuilds": "\(convergenceRebuilds)",
                "failureCount": "\(failures.count)",
                "catalogSnapshotDuration": restorePerfRecorder.formatMS(totalSearchCatalogSnapshotDurationMS),
                "searchRebuildDuration": restorePerfRecorder.formatMS(totalSearchIndexRebuildDurationMS),
                "pathLookupWarmDuration": restorePerfRecorder.formatMS(totalPathLookupWarmDurationMS),
                "barrierDuration": searchIndexBuildStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                "duration": searchIndexBuildStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
            ].merging(debugWorkspaceOpenTraceFields(), uniquingKeysWith: { current, _ in current })
            fields.merge(WorkspaceSwitchSearchIndexDiagnostics.fields(
                storeBefore: searchIndexBuildStoreWorkBefore,
                storeAfter: searchIndexBuildStoreWorkAfter,
                searchBefore: searchIndexBuildSearchWorkBefore,
                searchAfter: searchIndexBuildSearchWorkAfter,
                snapshot: snapshot,
                requestedCapability: searchCatalogRequirement
            ), uniquingKeysWith: { current, _ in current })
            restorePerfRecorder.event("workspaceSwitch.searchIndexBuild.end", fields: fields)
        #endif
        guard isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) else { return }
        if failures.isEmpty {
            setWorkspaceSearchReadinessState(
                .ready(
                    workspaceID: workspace.id,
                    generation: hydrationGeneration,
                    catalogGeneration: snapshot.generation,
                    indexedGeneration: indexGeneration,
                    diagnostics: snapshot.diagnostics
                )
            )
        } else {
            setWorkspaceSearchReadinessState(
                .degraded(
                    workspaceID: workspace.id,
                    generation: hydrationGeneration,
                    catalogGeneration: snapshot.generation,
                    indexedGeneration: indexGeneration,
                    failures: failures,
                    diagnostics: snapshot.diagnostics
                )
            )
        }

        switch gitDataRootLoadMode {
        case .inline:
            let gitDataStart = Date()
            #if DEBUG
                let gitDataStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            logWorkspaceSwitch("ensureGitDataRootLoaded BEGIN workspace=\"\(workspace.name)\" mode=inline")
            var gitDataOutcome = "success"
            do {
                _ = try await fileManager.ensureGitDataRootLoaded(
                    workspace: workspace,
                    workspaceManager: self,
                    refreshRootFolderStateAfterLoad: false
                )
            } catch {
                gitDataOutcome = error is CancellationError ? "cancelled" : "error"
                logWorkspaceSwitch(
                    "ensureGitDataRootLoaded FAILED workspace=\"\(workspace.name)\" " +
                        "mode=inline error=\(error.localizedDescription)"
                )
            }
            let gitDataDuration = Date().timeIntervalSince(gitDataStart)
            logWorkspaceSwitch("ensureGitDataRootLoaded END workspace=\"\(workspace.name)\" mode=inline duration=\(String(format: "%.3f", gitDataDuration))s outcome=\(gitDataOutcome)")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.gitDataLoad",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "isSystemWorkspace": "\(workspace.isSystemWorkspace)",
                        "mode": "inline",
                        "outcome": gitDataOutcome,
                        "duration": gitDataStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        case .deferredAfterSwitch:
            logWorkspaceSwitch("ensureGitDataRootLoaded SKIP workspace=\"\(workspace.name)\" mode=deferredAfterSwitch")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.gitDataLoad",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "isSystemWorkspace": "\(workspace.isSystemWorkspace)",
                        "mode": "deferredAfterSwitch",
                        "outcome": "skippedInline",
                        "duration": "0.0ms"
                    ]
                )
            #endif
        }

        logWorkspaceSwitch("loadWorkspaceFolders END workspace=\"\(workspace.name)\"")
        #if DEBUG
            restorePerfRecorder.event(
                "workspaceSwitch.loadWorkspaceFolders.end",
                fields: [
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "userRoots": "\(pathsToLoad.count)",
                    "duration": loadWorkspaceFoldersStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    func uniqueWorkspaceRootLoadRequests(for paths: [String]) -> [WorkspaceRootLoadRequest] {
        var seen = Set<String>()
        var requests: [WorkspaceRootLoadRequest] = []
        requests.reserveCapacity(paths.count)
        for (rootIndex, path) in paths.enumerated() {
            let stdURL = fileManager.canonicalURL(for: path, assumingDirectory: true)
            let canonicalPath = stdURL.path
            guard seen.insert(canonicalPath).inserted else { continue }
            requests.append(WorkspaceRootLoadRequest(
                rootIndex: rootIndex,
                canonicalPath: canonicalPath,
                rootName: stdURL.lastPathComponent
            ))
        }
        return requests
    }

    private func hydrateWorkspaceUserRootsBounded(
        _ requests: [WorkspaceRootLoadRequest],
        workspace: WorkspaceModel,
        hydrationGeneration: UInt64,
        maxConcurrentLoads: Int
    ) async -> [WorkspaceRootHydrationResult] {
        guard !requests.isEmpty, maxConcurrentLoads > 0 else { return [] }

        var nextRequestIndex = 0
        var results: [WorkspaceRootHydrationResult] = []
        results.reserveCapacity(requests.count)
        await withTaskGroup(of: WorkspaceRootHydrationResult.self) { group in
            func enqueueNext() {
                guard !Task.isCancelled, nextRequestIndex < requests.count else { return }
                let request = requests[nextRequestIndex]
                nextRequestIndex += 1
                group.addTask { @MainActor in
                    await self.hydrateWorkspaceUserRoot(
                        request,
                        workspace: workspace,
                        hydrationGeneration: hydrationGeneration
                    )
                }
            }

            let initialCount = min(maxConcurrentLoads, requests.count)
            for _ in 0 ..< initialCount {
                enqueueNext()
            }

            while let result = await group.next() {
                results.append(result)
                #if DEBUG
                    if let presentation = result.presentation, let workspaceRootHydrationDidReceiveRootForTesting {
                        await workspaceRootHydrationDidReceiveRootForTesting(workspace.id, presentation.root.id)
                    }
                #endif
                // Drain completed child receipts even after cancellation so the caller can abandon them.
                if Task.isCancelled {
                    group.cancelAll()
                } else {
                    enqueueNext()
                }
            }
        }
        return results
    }

    @MainActor
    private func hydrateWorkspaceUserRoot(
        _ request: WorkspaceRootLoadRequest,
        workspace: WorkspaceModel,
        hydrationGeneration: UInt64
    ) async -> WorkspaceRootHydrationResult {
        let perRootStart = Date()
        #if DEBUG
            let perRootStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        logWorkspaceSwitch("hydrateRoot BEGIN root=\"\(request.canonicalPath)\"")

        do {
            try Task.checkCancellation()
            #if DEBUG
                debugRecordUserRootLoadStart(workspace: workspace, hydrationGeneration: hydrationGeneration, request: request)
                let rootLoadDebugContext = debugRootLoadContext(
                    workspace: workspace,
                    hydrationGeneration: hydrationGeneration,
                    request: request
                )
                let presentation = try await WorkspaceRootLoadDiagnostics.withContext(
                    rootLoadDebugContext,
                    path: request.canonicalPath
                ) {
                    try await fileManager.workspaceFileContextStore.loadRootForPresentation(
                        path: request.canonicalPath,
                        isSystemRoot: false,
                        kind: .primaryWorkspace,
                        respectRepoIgnore: fileManager.respectRepoIgnore,
                        respectCursorignore: fileManager.respectCursorignore,
                        skipSymlinks: fileManager.skipSymlinks,
                        enableHierarchicalIgnores: fileManager.enableHierarchicalIgnores
                    )
                }
            #else
                let presentation = try await fileManager.workspaceFileContextStore.loadRootForPresentation(
                    path: request.canonicalPath,
                    isSystemRoot: false,
                    kind: .primaryWorkspace,
                    respectRepoIgnore: fileManager.respectRepoIgnore,
                    respectCursorignore: fileManager.respectCursorignore,
                    skipSymlinks: fileManager.skipSymlinks,
                    enableHierarchicalIgnores: fileManager.enableHierarchicalIgnores
                )
            #endif
            if Task.isCancelled || !isHydrationGenerationCurrent(hydrationGeneration, workspaceID: workspace.id) {
                await fileManager.settleRootPresentation(presentation, attached: false)
                throw CancellationError()
            }
            let rootRecord = presentation.root
            #if DEBUG
                debugRecordRootShellPossible(
                    workspace: workspace,
                    hydrationGeneration: hydrationGeneration,
                    request: request,
                    rootRecord: rootRecord
                )
            #endif
            let perRootDuration = Date().timeIntervalSince(perRootStart)
            logWorkspaceSwitch("hydrateRoot END root=\"\(request.canonicalPath)\" duration=\(String(format: "%.3f", perRootDuration))s")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.userRootCatalogHydration",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "rootIndex": "\(request.rootIndex)",
                        "rootName": request.rootName,
                        "rootID": restorePerfRecorder.shortID(rootRecord.id),
                        "outcome": "success",
                        "duration": perRootStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return WorkspaceRootHydrationResult(
                request: request,
                presentation: presentation,
                failure: nil,
                wasCancelled: false
            )
        } catch is CancellationError {
            let perRootDuration = Date().timeIntervalSince(perRootStart)
            logWorkspaceSwitch("hydrateRoot CANCELLED root=\"\(request.canonicalPath)\" duration=\(String(format: "%.3f", perRootDuration))s")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.userRootCatalogHydration",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "rootIndex": "\(request.rootIndex)",
                        "rootName": request.rootName,
                        "outcome": "cancelled",
                        "duration": perRootStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return WorkspaceRootHydrationResult(
                request: request,
                presentation: nil,
                failure: nil,
                wasCancelled: true
            )
        } catch {
            let perRootDuration = Date().timeIntervalSince(perRootStart)
            Self.logger.error("hydrateRoot ERROR root=\"\(request.canonicalPath)\" duration=\(String(format: "%.3f", perRootDuration))s error=\(error)")
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.loadWorkspaceFolders.userRootCatalogHydration",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "rootIndex": "\(request.rootIndex)",
                        "rootName": request.rootName,
                        "outcome": "error",
                        "duration": perRootStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return WorkspaceRootHydrationResult(
                request: request,
                presentation: nil,
                failure: WorkspaceRootLoadFailure(
                    rootPath: request.canonicalPath,
                    kind: .primaryWorkspace,
                    errorDescription: String(describing: error)
                ),
                wasCancelled: false
            )
        }
    }

    nonisolated static func workspaceByApplyingSelection(
        _ selection: StoredSelection,
        toActiveTab activeTabID: UUID,
        in workspace: WorkspaceModel
    ) -> (workspace: WorkspaceModel, applied: Bool) {
        guard let tabIndex = workspace.composeTabs.firstIndex(where: { $0.id == activeTabID }) else {
            return (workspace, false)
        }
        var updated = workspace
        updated.composeTabs[tabIndex].selection = selection
        return (updated, true)
    }
}
