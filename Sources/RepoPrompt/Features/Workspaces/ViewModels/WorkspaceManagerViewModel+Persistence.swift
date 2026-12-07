import Combine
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
    // MARK: - Global disk-writer

    // Shared actor for serialized workspace disk writes across all windows

    // MARK: - Save/Load Single Workspace

    @discardableResult
    func saveWorkspaceAsync(
        workspaceID: UUID,
        fileURL: URL,
        source: WorkspaceSaveSource = .saveWorkspaceAsync,
        remainingRetryCount: Int = 1,
        ownSaveFence: OwnSaveFence? = nil,
        recaptureActivationGeneration: UInt64? = nil
    ) async -> Result<Int, WorkspacePersistenceFailure> {
        guard !Task.isCancelled,
              isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceID)
        else {
            return .failure(WorkspacePersistenceFailure(category: .cancelled))
        }
        guard let initialIndex = workspaceIndex(for: workspaceID) else {
            return .failure(WorkspacePersistenceFailure(category: .workspaceChanged))
        }
        guard !workspaces[initialIndex].isEphemeral else {
            return .success(stateVersionByWorkspaceID[workspaceID, default: 0])
        }
        guard !agentAdmissionRecoveryOwnsWorkspace(workspaceID) else {
            return .failure(WorkspacePersistenceFailure(category: .durabilityUncertain))
        }
        // Publications at or before this point are included in the model this save persists.
        let publicationGenerationAtStart = workingPublicationGenerationByWorkspaceID[workspaceID, default: 0]
        if domainWorkspaceAuthorityClient != nil {
            do {
                let result = try await persistWorkspaceThroughDomainAuthority(
                    workspaces[initialIndex],
                    targetURL: fileURL,
                    preserveDiskRepoPathsIfUnchangedSinceBaseline: true,
                    source: source,
                    remainingRetryCount: remainingRetryCount,
                    ownedPublicationGeneration: publicationGenerationAtStart,
                    ownSaveFence: ownSaveFence,
                    recaptureActivationGeneration: recaptureActivationGeneration
                )
                lastSavedVersionByWorkspaceID[workspaceID] = result.savedStateVersion
                markWorkingPublicationSaved(
                    workspaceID: workspaceID,
                    generation: result.ownedPublicationGeneration ?? publicationGenerationAtStart
                )
                return .success(result.savedStateVersion)
            } catch let failure as WorkspacePersistenceFailure {
                return .failure(failure)
            } catch is CancellationError {
                return .failure(WorkspacePersistenceFailure(category: .cancelled))
            } catch WorkspaceDirectWriteError.ephemeralWorkspace {
                return .failure(WorkspacePersistenceFailure(category: .workspaceChanged))
            } catch let error as DomainWorkspaceAuthorityOperationError {
                reportDomainAuthorityIssue(error.outcome, operation: "save_workspace")
                return .failure(WorkspacePersistenceFailure(outcome: error.outcome, workingCommitted: error.workingCommitted))
            } catch {
                reportDomainAuthorityFailure(
                    error,
                    workspaceID: workspaceID,
                    operation: "save_workspace"
                )
                return .failure(WorkspacePersistenceFailure(
                    category: .durabilityUncertain,
                    authorityStarted: true
                ))
            }
        }
        await workspaceDiskWriter.flush(url: fileURL)
        guard !Task.isCancelled,
              isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceID)
        else {
            return .failure(WorkspacePersistenceFailure(category: .cancelled))
        }
        guard let currentIndex = workspaceIndex(for: workspaceID),
              !workspaces[currentIndex].isEphemeral
        else {
            return .failure(WorkspacePersistenceFailure(category: .workspaceChanged))
        }

        let current = workspaces[currentIndex]
        let capturedStateVersion = stateVersionByWorkspaceID[workspaceID, default: 0]
        let lastSyncedRepoPaths = lastSyncedRepoPathsByWorkspaceID[workspaceID]
        #if DEBUG
            workspaceSaveAttemptCountByWorkspaceIDForTesting[workspaceID, default: 0] += 1
        #endif

        do {
            let (merged, data, indexFieldsChanged, preservedDiskRepoPaths) = try await Task.detached(priority: .utility) {
                try AppProfileLocations.current.validateMetadataFile(fileURL)
                let workspaceDir = fileURL.deletingLastPathComponent()
                let chatsDir = workspaceDir.appendingPathComponent("Chats", isDirectory: true)
                let fm = FileManager.default

                if !fm.fileExists(atPath: workspaceDir.path) {
                    do {
                        try fm.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
                    } catch CocoaError.fileWriteFileExists {
                        // Directory was created concurrently; safe to ignore
                    }
                }

                if !fm.fileExists(atPath: chatsDir.path) {
                    do {
                        try fm.createDirectory(at: chatsDir, withIntermediateDirectories: true)
                    } catch CocoaError.fileWriteFileExists {
                        // Directory was created concurrently; safe to ignore
                    }
                }

                let diskWorkspace: WorkspaceModel? = if fm.fileExists(atPath: fileURL.path) {
                    try? Self.loadWorkspaceFromFile(at: fileURL, scheduleNormalizationWriteback: false)
                } else {
                    nil
                }

                let mergeResult = Self.workspaceForSavePreservingDiskRepoPaths(
                    current: current,
                    diskWorkspace: diskWorkspace,
                    lastSyncedRepoPaths: lastSyncedRepoPaths
                )
                let merged = mergeResult.workspace
                let data = try JSONEncoder().encode(merged)
                let indexFieldsChanged =
                    (merged.name != current.name) ||
                    (merged.customStoragePath != current.customStoragePath) ||
                    (merged.isSystemWorkspace != current.isSystemWorkspace) ||
                    (merged.isHiddenInMenus != current.isHiddenInMenus)

                return (merged, data, indexFieldsChanged, mergeResult.preservedDiskRepoPaths)
            }.value

            #if DEBUG
                await workspaceSavePreparationDidFinishHandlerForTesting?(
                    workspaceID,
                    fileURL,
                    remainingRetryCount
                )
            #endif
            guard !Task.isCancelled,
                  isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceID)
            else {
                return .failure(WorkspacePersistenceFailure(category: .cancelled))
            }
            guard let latestIndex = workspaceIndex(for: workspaceID),
                  !workspaces[latestIndex].isEphemeral
            else {
                return .failure(WorkspacePersistenceFailure(category: .workspaceChanged))
            }
            let latestStateVersion = stateVersionByWorkspaceID[workspaceID, default: 0]
            let preparationDecision = workspaceSavePreparationDecision(
                capturedStateVersion: capturedStateVersion,
                latestStateVersion: latestStateVersion,
                remainingRetryCount: remainingRetryCount
            )
            if preparationDecision != .current {
                recordAgentAdmissionLocalRetry(
                    workspaceID: workspaceID,
                    capturedStateVersion: capturedStateVersion,
                    latestStateVersion: latestStateVersion,
                    remainingRetryCount: remainingRetryCount,
                    source: source
                )
                #if DEBUG
                    restorePerfRecorder.event(
                        "workspaceSave.stalePayload.retry",
                        fields: [
                            "workspaceID": restorePerfRecorder.shortID(workspaceID),
                            "capturedVersion": "\(capturedStateVersion)",
                            "latestVersion": "\(latestStateVersion)"
                        ]
                    )
                #endif
            }
            switch preparationDecision {
            case .current:
                break
            case let .retry(nextRemainingCount):
                if workspaces[latestIndex] == current {
                    _ = try recaptureWorkspaceForSaveRetry(
                        workspaceID: workspaceID, activationGeneration: recaptureActivationGeneration,
                        fileURL: fileURL, source: source
                    )
                }
                return await saveWorkspaceAsync(
                    workspaceID: workspaceID,
                    fileURL: fileURL,
                    source: source,
                    remainingRetryCount: nextRemainingCount,
                    ownSaveFence: ownSaveFence,
                    recaptureActivationGeneration: recaptureActivationGeneration
                )
            case .exhausted:
                return .failure(WorkspacePersistenceFailure(
                    category: .localSavePreparationRetryExhausted
                ))
            }

            var publishedWorkspace = workspaces[latestIndex]
            if indexFieldsChanged {
                publishedWorkspace.name = merged.name
                publishedWorkspace.customStoragePath = merged.customStoragePath
                publishedWorkspace.isSystemWorkspace = merged.isSystemWorkspace
                publishedWorkspace.isHiddenInMenus = merged.isHiddenInMenus
            }
            if preservedDiskRepoPaths {
                publishedWorkspace.repoPaths = merged.repoPaths
            }
            if publishedWorkspace != workspaces[latestIndex] {
                workspaces[latestIndex] = publishedWorkspace
            }
            recordRepoPathBaseline(for: merged)

            let metadata = workspaceSaveMetadata(for: merged, source: source)
            WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
            let receipt = await workspaceDiskWriter.enqueueWorkspaceAwaitingReceipt(data: data, url: fileURL, metadata: metadata)
            switch receipt {
            case .written:
                clearRecoveryBackupBlock(workspaceID: workspaceID, durableStateVersion: capturedStateVersion, committedPhase: .saved)
            case .skipped:
                break
            case let .failed(failure):
                if let blocked = failure.error as? WorkspaceRecoveryBackupBlockedError {
                    recordRecoveryBackupBlock(
                        workspaceID: workspaceID,
                        draft: merged,
                        stateVersion: capturedStateVersion,
                        reason: blocked.reason,
                        phase: .saved
                    )
                    return .failure(WorkspacePersistenceFailure(
                        category: .recoveryBackupBlocked,
                        domainDiagnostic: blocked.reason
                    ))
                }
                // Any other write failure (ENOSPC, EACCES, ...) is a failed save, not a success.
                return .failure(WorkspacePersistenceFailure(
                    category: .persistenceFailure,
                    domainDiagnostic: String(describing: failure.error)
                ))
            }

            if indexFieldsChanged, workspaceIndex(for: workspaceID) != nil {
                await rebuildAndSaveIndexAsync()
            }
            return .success(capturedStateVersion)
        } catch let failure as WorkspacePersistenceFailure {
            return .failure(failure)
        } catch {
            print("💾 Failed to serialize workspace: \(error)")
            return .failure(WorkspacePersistenceFailure(category: .persistenceFailure))
        }
    }

    func scheduleSave(
        workspaceID: UUID, fileURL: URL, source: WorkspaceSaveSource,
        recaptureActivationGeneration: UInt64? = nil
    ) {
        guard workspace(withID: workspaceID)?.isEphemeral != true,
              !agentAdmissionRecoveryOwnsWorkspace(workspaceID)
        else { return }
        abandonAgentAdmissionRecoveryWorkingCommits(workspaceID: workspaceID)
        let taskID = UUID()
        let fence = currentOwnSaveFence(workspaceID: workspaceID)
        // Own saves of one workspace run in order, so each starts from the previous one's authority
        // outcome instead of racing it with a stale CAS baseline (e.g. the window-close capture
        // following a still-running tab-creation save).
        // An in-flight poll save of this workspace is a predecessor too.
        let predecessors = ownTrackedSaveTasks(workspaceID: workspaceID)
        let task = Task { @MainActor [weak self] in
            defer {
                self?.scheduledWorkspaceSaveTasks[workspaceID]?.removeValue(forKey: taskID)
                if self?.scheduledWorkspaceSaveTasks[workspaceID]?.isEmpty == true {
                    self?.scheduledWorkspaceSaveTasks.removeValue(forKey: workspaceID)
                }
            }
            for predecessor in predecessors {
                await predecessor.value
            }
            await self?.saveWorkspaceAsync(
                workspaceID: workspaceID,
                fileURL: fileURL,
                source: source,
                ownSaveFence: fence,
                recaptureActivationGeneration: recaptureActivationGeneration
            )
        }
        scheduledWorkspaceSaveTasks[workspaceID, default: [:]][taskID] = task
        #if DEBUG
            ownSaveDidRegisterHandlerForTesting?(workspaceID, predecessors.count)
        #endif
    }

    struct DomainAuthoritySaveResult {
        let savedStateVersion: Int
        let fileURL: URL
        let outcome: DomainCommandOutcome
        let ownedPublicationGeneration: UInt64?
    }

    /// The name or visibility change an optimistic setter is saving. Another window's
    /// save can replace this window's copy while the save is suspended, or win the authority's
    /// revision check first; the save then applies the change again to that window's adopted save
    /// instead of saving the replacement as if it carried the change, or dropping it.
    struct WorkspaceSaveFieldIntent {
        /// Applies the change and returns true while the requesting setter still owns it and the
        /// workspace still accepts it. A rename requires a name observed or requested by this
        /// window's pending choices, so it cannot replace an unrelated peer rename.
        let apply: @MainActor (inout WorkspaceModel) -> Bool
    }

    /// Extra attempts a field save may spend applying its change again to another window's save,
    /// whether that save won the revision check or was reinstalled over the change in memory,
    /// before the failure is returned to the setter. Other saves get none.
    private static let fieldIntentRebaseLimit = 7
    /// The proposal may differ from the local model for an explicit direct save. Both it and
    /// the observed model must keep the revision under which the save began across suspensions.
    private struct DomainAuthoritySaveCapture {
        let localWorkspace: WorkspaceModel
        let stateVersion: Int
        let revisions: DomainRevisionState?
        let digest: String?
        let fileURL: URL
        let rootEditGeneration: UInt64
        let adoptionGeneration: UInt64
        let writeBaseline: FullDocumentWriteBaseline?
    }

    private func domainAuthoritySaveCaptureIsCurrent(_ capture: DomainAuthoritySaveCapture) -> Bool {
        let id = capture.localWorkspace.id
        return workspace(withID: id) == capture.localWorkspace
            && stateVersionByWorkspaceID[id, default: 0] == capture.stateVersion
            && domainWorkspaceRevisionsByID[id]?.workingRevision == capture.revisions?.workingRevision
            && domainWorkspaceDigestsByID[id] == capture.digest
            && rootEditGenerationByWorkspaceID[id, default: 0] == capture.rootEditGeneration
            && fullDocumentAdoptionGenerations[id, default: 0] == capture.adoptionGeneration
            && workspaceFileURL(for: capture.localWorkspace) == capture.fileURL
    }

    #if DEBUG
        /// Value-only conflict evidence: names of differing stored properties, never their contents.
        static func workspaceModelDiffLabelsForTesting(_ current: WorkspaceModel?, _ captured: WorkspaceModel) -> String {
            guard let current else { return "missing" }
            func differing(_ lhs: Any, _ rhs: Any) -> [(String, Any, Any)] {
                zip(Mirror(reflecting: lhs).children, Mirror(reflecting: rhs).children).compactMap { left, right in
                    String(reflecting: left.value) == String(reflecting: right.value)
                        ? nil : (left.label ?? "?", left.value, right.value)
                }
            }
            var labels: [String] = []
            for (label, left, right) in differing(current, captured) {
                if let leftTabs = left as? [ComposeTabState], let rightTabs = right as? [ComposeTabState],
                   leftTabs.count == rightTabs.count
                {
                    for (index, pair) in zip(leftTabs, rightTabs).enumerated() {
                        labels += differing(pair.0, pair.1).map { "\(label)[\(index)].\($0.0)" }
                    }
                } else {
                    labels.append(label)
                }
            }
            return labels.isEmpty ? "none" : labels.joined(separator: ",")
        }
    #endif

    func invalidateWorkspaceLocationLabels(workspaceID: UUID, previousName: String, name: String) {
        if AgentMonitorLocationLabelFormatter.label(worktreeLabel: nil, workspaceName: previousName)
            != AgentMonitorLocationLabelFormatter.label(worktreeLabel: nil, workspaceName: name)
        {
            AgentSessionLinkLocationInvalidationSink.locationLabelsChanged(inWorkspace: workspaceID)
        }
    }

    private func publishRebasedWorkspace(_ workspace: WorkspaceModel) {
        guard let index = workspaceIndex(for: workspace.id), workspaces[index] != workspace else { return }
        let previousName = workspaces[index].name
        workspaces[index] = workspace
        invalidateWorkspaceLocationLabels(workspaceID: workspace.id, previousName: previousName, name: workspace.name)
    }

    private func retryStaleDomainAuthoritySave(
        proposal: WorkspaceModel,
        capture: DomainAuthoritySaveCapture,
        targetURL: URL,
        preserveDiskRepoPathsIfUnchangedSinceBaseline: Bool,
        source: WorkspaceSaveSource,
        remainingRetryCount: Int,
        creationOperationID: UUID?,
        issueClearance: DomainAuthorityIssueClearance,
        ownedPublicationGeneration: UInt64?,
        ownSaveFence: OwnSaveFence?,
        recaptureActivationGeneration: UInt64?,
        fieldIntent: WorkspaceSaveFieldIntent?,
        remainingFieldIntentRebases: Int
    ) async throws -> DomainAuthoritySaveResult {
        try Task.checkCancellation()
        #if DEBUG
            // Value-only conflict evidence: no document, path, prompt or selection contents.
            workspaceSaveConflictHandlerForTesting?([
                "workspace": String(proposal.id.uuidString.prefix(8)),
                "writerManager": String(instanceID.uuidString.prefix(8)),
                "writerWindow": domainWorkspaceAuthorityClient.map { String($0.windowID) } ?? "none",
                "source": source.description,
                "stateWriter": lastStateVersionWriterForTesting[proposal.id] ?? "none",
                "capturedState": String(capture.stateVersion),
                "currentState": String(stateVersionByWorkspaceID[proposal.id, default: 0]),
                "modelEqual": String(workspace(withID: proposal.id) == capture.localWorkspace),
                "modelDiff": Self.workspaceModelDiffLabelsForTesting(workspace(withID: proposal.id), capture.localWorkspace),
                "capturedWorking": capture.revisions.map { String($0.workingRevision) } ?? "none",
                "currentWorking": domainWorkspaceRevisionsByID[proposal.id].map { String($0.workingRevision) } ?? "none",
                "capturedSaved": capture.revisions.map { String($0.savedRevision) } ?? "none",
                "currentSaved": domainWorkspaceRevisionsByID[proposal.id].map { String($0.savedRevision) } ?? "none",
                "capturedAdoption": String(capture.adoptionGeneration),
                "currentAdoption": String(fullDocumentAdoptionGenerations[proposal.id, default: 0]),
                "capturedRoot": String(capture.rootEditGeneration),
                "currentRoot": String(rootEditGenerationByWorkspaceID[proposal.id, default: 0]),
                "remainingRetries": String(remainingRetryCount),
                "recaptureActivation": recaptureActivationGeneration.map(String.init) ?? "none",
                "currentActivation": String(rootActivationGeneration),
                "activeOwner": String(activeWorkspaceID == proposal.id),
                "switching": String(isSwitchingWorkspace),
                "refreshing": String(isRefreshing),
                "closing": String(isPreparingForWindowClose)
            ])
        #endif
        guard var current = workspace(withID: proposal.id) else { throw WorkspaceDirectWriteError.workspaceUnavailable }
        guard !current.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        guard isOwnSaveFenceCurrent(ownSaveFence, workspaceID: proposal.id) else {
            throw WorkspacePersistenceFailure(category: .cancelled)
        }
        guard workspaceFileURL(for: current) == capture.fileURL,
              proposal == capture.localWorkspace,
              source != .duplicateCleanupCanonicalMerge,
              source != .duplicateCleanupRetireDuplicate,
              source != .consolidatedWorkspaceRestore
        else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }

        let currentGeneration = fullDocumentAdoptionGenerations[proposal.id, default: 0]
        if source == .agentSessionLifecycleAdmission, currentGeneration != capture.adoptionGeneration {
            // Only the initiating admission can carry its exact unpublished tab across a
            // peer adoption. An ordinary retry would otherwise save the peer projection and
            // report success without ever writing that tab.
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        if currentGeneration != capture.adoptionGeneration,
           domainWorkspaceDigestsByID[proposal.id] == capture.digest,
           fieldIntent == nil || fullDocumentWriteBaseline(workspaceID: proposal.id) == nil
        {
            // Reinstalling the same canonical bytes can still discard a local proposal. It is
            // not the committed predecessor handoff for which this retry preserves descendants.
            // A field save applies its change to the reinstalled bytes below, so it continues.
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        // A joined own publisher may have committed while the newer local model was captured.
        // Its accepted receipt preserves that model's ancestry within the same adoption. A
        // refreshed peer baseline alone cannot provide this evidence.
        let retainedWriteLineage = capture.writeBaseline != nil
            && currentGeneration == capture.adoptionGeneration
            && fullDocumentWriteBaseline(workspaceID: proposal.id)?.adoptionGeneration == capture.adoptionGeneration
        if !retainedWriteLineage,
           domainWorkspaceRevisionsByID[proposal.id]?.workingRevision != capture.revisions?.workingRevision
           || domainWorkspaceDigestsByID[proposal.id] != capture.digest
        {
            // A field save writes only its own field onto `current`, which may already carry this
            // window's other field replays made since adoption. It needs proof that `current`
            // descends from the adopted document, not that it equals it.
            let descendsFromAdoptedDocument = fieldIntent != nil
                && fullDocumentWriteBaseline(workspaceID: proposal.id) != nil
            if !descendsFromAdoptedDocument {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                let digest = try DomainContentDigest.sha256(encoder.encode(current))
                guard digest == domainWorkspaceDigestsByID[proposal.id] else {
                    throw WorkspacePersistenceFailure(category: .workspaceChanged)
                }
            }
        }
        // A field save re-applies its change below, so once its ordinary retry is spent it may
        // keep rebasing on its own bounded allowance.
        var nextRetryCount = remainingRetryCount - 1
        var nextFieldIntentRebases = remainingFieldIntentRebases
        if remainingRetryCount <= 0 {
            guard fieldIntent != nil, remainingFieldIntentRebases > 0 else {
                throw WorkspacePersistenceFailure(category: .localSavePreparationRetryExhausted)
            }
            nextRetryCount = 0
            nextFieldIntentRebases -= 1
        }
        recordAgentAdmissionLocalRetry(
            workspaceID: proposal.id,
            capturedStateVersion: capture.stateVersion,
            latestStateVersion: stateVersionByWorkspaceID[proposal.id, default: 0],
            remainingRetryCount: remainingRetryCount,
            source: source
        )
        var retryPublicationGeneration = ownedPublicationGeneration
        if current == capture.localWorkspace,
           stateVersionByWorkspaceID[proposal.id, default: 0] != capture.stateVersion,
           let generation = try recaptureWorkspaceForSaveRetry(
               workspaceID: proposal.id, activationGeneration: recaptureActivationGeneration,
               fileURL: capture.fileURL, source: source
           )
        {
            // Do not stamp old stored bytes with a newer UI version and then reject the
            // deferred publication of the same edit. Already-mutated models retain their
            // existing stored authority; only an unmaterialized active UI edit is recaptured.
            guard let recaptured = workspace(withID: proposal.id) else { throw WorkspaceDirectWriteError.workspaceUnavailable }
            current = recaptured
            retryPublicationGeneration = generation
        }
        if let fieldIntent {
            // `current` may be another window's adopted save, which lacks this change. Apply it
            // on top so that window's edits survive too, and show it here: this window's own
            // committed save is not echoed back to it.
            try validateConsolidationLifecycle(proposal)
            guard fieldIntent.apply(&current) else {
                throw WorkspacePersistenceFailure(category: .cancelled)
            }
            publishRebasedWorkspace(current)
        }
        return try await persistWorkspaceThroughDomainAuthority(
            current,
            targetURL: targetURL,
            preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
            source: source,
            remainingRetryCount: nextRetryCount,
            creationOperationID: creationOperationID,
            issueClearance: issueClearance,
            ownedPublicationGeneration: retryPublicationGeneration,
            ownSaveFence: ownSaveFence,
            recaptureActivationGeneration: recaptureActivationGeneration,
            fieldIntent: fieldIntent,
            remainingFieldIntentRebases: nextFieldIntentRebases
        )
    }

    /// Waits, through the bridge's existing catalog refresh, until this window has adopted the save
    /// that won the revision check, then applies `fieldIntent` to that adopted copy and shows it.
    /// Returns nil when the change no longer applies or no adopted copy is writable after two
    /// refreshes; the caller then returns the conflict.
    private func workspaceRebasingFieldIntentAfterConflict(
        proposal: WorkspaceModel,
        fileURL: URL,
        fieldIntent: WorkspaceSaveFieldIntent,
        ownSaveFence: OwnSaveFence?
    ) async throws -> WorkspaceModel? {
        let workspaceID = proposal.id
        guard let refresh = domainCatalogRefreshAwaiter else { return nil }
        for _ in 0 ..< 2 {
            // Stop if the refresh did not complete for the current bridge run; adoption itself is
            // proven separately by the write baseline below.
            guard await refresh() else { return nil }
            try Task.checkCancellation()
            guard !isPreparingForWindowClose,
                  isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceID),
                  var current = workspace(withID: workspaceID), !current.isEphemeral,
                  workspaceFileURL(for: current) == fileURL
            else { return nil }
            guard fullDocumentWriteBaseline(workspaceID: workspaceID) != nil else { continue }
            guard !pendingConsolidatedRestoreIDs.contains(workspaceID),
                  current.consolidatedIntoWorkspaceID == proposal.consolidatedIntoWorkspaceID,
                  fieldIntent.apply(&current)
            else { return nil }
            publishRebasedWorkspace(current)
            return current
        }
        return nil
    }

    func persistWorkspaceThroughDomainAuthority(
        _ workspace: WorkspaceModel,
        targetURL: URL,
        preserveDiskRepoPathsIfUnchangedSinceBaseline: Bool,
        source: WorkspaceSaveSource,
        remainingRetryCount: Int,
        creationOperationID: UUID? = nil,
        issueClearance: DomainAuthorityIssueClearance? = nil,
        ownedPublicationGeneration: UInt64? = nil,
        ownSaveFence: OwnSaveFence? = nil,
        recaptureActivationGeneration: UInt64? = nil,
        fieldIntent: WorkspaceSaveFieldIntent? = nil,
        remainingFieldIntentRebases: Int = 0
    ) async throws -> DomainAuthoritySaveResult {
        let issueClearance = issueClearance ?? DomainAuthorityIssueClearance(issueID: domainWorkspaceAuthorityIssue?.id)
        guard !workspace.isEphemeral else {
            throw WorkspaceDirectWriteError.ephemeralWorkspace
        }
        guard let domainWorkspaceAuthorityClient else {
            throw NSError(
                domain: "RepoPrompt.DomainWorkspaceAuthority",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Runtime workspace authority is unavailable"]
            )
        }
        try Task.checkCancellation()

        guard let localWorkspace = self.workspace(withID: workspace.id) else {
            throw WorkspaceDirectWriteError.workspaceUnavailable
        }
        guard catalogApplicationDepth == 0, !requiresFullCatalogReconciliation else {
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        let writeBaseline = fullDocumentWriteBaseline(workspaceID: workspace.id)
        if domainWorkspaceRevisionsByID[workspace.id] != nil, writeBaseline == nil {
            requestFullDocumentAdoption(workspaceID: workspace.id)
            throw WorkspacePersistenceFailure(category: .workspaceChanged)
        }
        let capture = DomainAuthoritySaveCapture(
            localWorkspace: localWorkspace,
            stateVersion: stateVersionByWorkspaceID[workspace.id, default: 0],
            revisions: domainWorkspaceRevisionsByID[workspace.id],
            digest: domainWorkspaceDigestsByID[workspace.id],
            fileURL: workspaceFileURL(for: localWorkspace),
            rootEditGeneration: rootEditGenerationByWorkspaceID[workspace.id, default: 0],
            adoptionGeneration: fullDocumentAdoptionGenerations[workspace.id, default: 0],
            writeBaseline: writeBaseline
        )

        // An explicit save supersedes a queued presentation capture. Await cancellation so a
        // delayed working commit cannot land after the saved revision.
        if let pending = domainWorkingCommitTasks.removeValue(forKey: workspace.id) {
            pending.cancel()
            await pending.value
        }
        try Task.checkCancellation()
        guard domainAuthoritySaveCaptureIsCurrent(capture) else {
            return try await retryStaleDomainAuthoritySave(
                proposal: workspace, capture: capture, targetURL: targetURL,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                source: source, remainingRetryCount: remainingRetryCount,
                creationOperationID: creationOperationID, issueClearance: issueClearance,
                ownedPublicationGeneration: ownedPublicationGeneration, ownSaveFence: ownSaveFence,
                recaptureActivationGeneration: recaptureActivationGeneration, fieldIntent: fieldIntent,
                remainingFieldIntentRebases: remainingFieldIntentRebases
            )
        }

        let requiresExactSnapshotAttempt = source == .duplicateCleanupCanonicalMerge
            || source == .duplicateCleanupRetireDuplicate
            || source == .consolidatedWorkspaceRestore
        let staleCleanupAttemptError = NSError(
            domain: "WorkspaceDuplicateCleanup",
            code: 8,
            userInfo: [NSLocalizedDescriptionKey: "Workspace changed before the exact cleanup save could begin."]
        )
        if requiresExactSnapshotAttempt {
            // Feature-owned consolidation writes pin their exact model and CAS baseline before any
            // later suspension. Ordinary saves retain their predecessor payload and CAS flow.
            guard let current = self.workspace(withID: workspace.id),
                  current == workspace,
                  domainWorkspaceRevisionsByID[workspace.id]?.workingRevision != nil,
                  domainWorkspaceDigestsByID[workspace.id] != nil
            else {
                throw staleCleanupAttemptError
            }
        }
        let exactExpectedRevisionState = requiresExactSnapshotAttempt
            ? domainWorkspaceRevisionsByID[workspace.id]
            : nil
        let exactExpectedWorkspaceRevision = exactExpectedRevisionState?.workingRevision
        let exactExpectedContentDigest = requiresExactSnapshotAttempt
            ? domainWorkspaceDigestsByID[workspace.id]
            : nil

        let capturedStateVersion = capture.stateVersion
        let capturedRootEditGeneration = capture.rootEditGeneration
        let lastSyncedRepoPaths = lastSyncedRepoPathsByWorkspaceID[workspace.id]
        // Runtime working roots can intentionally differ from saved bytes after a
        // partial save. Root preservation follows observed authority, never stale disk.
        let canonicalRepoPaths = canonicalRootStateByWorkspaceID[workspace.id]?.repoPaths
        #if DEBUG
            workspaceSaveAttemptCountByWorkspaceIDForTesting[workspace.id, default: 0] += 1
        #endif

        let mergeResult: (workspace: WorkspaceModel, preservedDiskRepoPaths: Bool) = if requiresExactSnapshotAttempt,
                                                                                        !preserveDiskRepoPathsIfUnchangedSinceBaseline
        {
            (workspace, false)
        } else {
            // Preserve the ordinary merge/retry chronology. Only its root-source input
            // changes under runtime authority; legacy saves still read the saved file.
            await Task.detached(priority: .utility) {
                let diskWorkspace: WorkspaceModel? = if FileManager.default.fileExists(atPath: targetURL.path) {
                    try? Self.loadWorkspaceFromFile(at: targetURL, scheduleNormalizationWriteback: false)
                } else {
                    nil
                }
                var rootAuthorityWorkspace = diskWorkspace
                if let canonicalRepoPaths {
                    rootAuthorityWorkspace = workspace
                    rootAuthorityWorkspace?.repoPaths = canonicalRepoPaths
                }
                return Self.workspaceForSavePreservingDiskRepoPaths(
                    current: workspace,
                    diskWorkspace: rootAuthorityWorkspace,
                    lastSyncedRepoPaths: lastSyncedRepoPaths,
                    modificationDate: workspace.dateModified
                )
            }.value
        }
        let workspaceToSave = mergeResult.workspace
        guard let currentWorkspace = self.workspace(withID: workspaceToSave.id) else {
            throw WorkspaceDirectWriteError.workspaceUnavailable
        }
        guard !currentWorkspace.isEphemeral else {
            throw WorkspaceDirectWriteError.ephemeralWorkspace
        }

        // Encode/hash once off main. The existing post-preparation capture, lifecycle and own-save
        // fences below also cover this suspension; no prepared bytes authorize a later stale write.
        let preparedDocument = try await WorkspaceFileDecodeCache.shared.documentPreparation.document(for: workspaceToSave, fileURL: targetURL)
        #if DEBUG
            await workspaceSavePreparationDidFinishHandlerForTesting?(
                workspace.id,
                targetURL,
                remainingRetryCount
            )
        #endif
        try Task.checkCancellation()
        if !requiresExactSnapshotAttempt {
            try validateConsolidationLifecycle(workspaceToSave)
        }
        guard self.workspace(withID: workspace.id) != nil else {
            throw WorkspaceDirectWriteError.workspaceUnavailable
        }
        guard self.workspace(withID: workspace.id)?.isEphemeral != true else {
            throw WorkspaceDirectWriteError.ephemeralWorkspace
        }
        if requiresExactSnapshotAttempt {
            guard let current = self.workspace(withID: workspace.id), current == workspace else {
                throw staleCleanupAttemptError
            }
        }
        guard domainAuthoritySaveCaptureIsCurrent(capture) else {
            return try await retryStaleDomainAuthoritySave(
                proposal: workspace, capture: capture, targetURL: targetURL,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                source: source, remainingRetryCount: remainingRetryCount,
                creationOperationID: creationOperationID, issueClearance: issueClearance,
                ownedPublicationGeneration: ownedPublicationGeneration, ownSaveFence: ownSaveFence,
                recaptureActivationGeneration: recaptureActivationGeneration, fieldIntent: fieldIntent,
                remainingFieldIntentRebases: remainingFieldIntentRebases
            )
        }
        guard isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspace.id) else {
            throw WorkspacePersistenceFailure(category: .cancelled)
        }

        let outcome: DomainCommandOutcome
        var workingCommitted = false
        var pendingOperationIDs: [UUID] = []
        defer { pendingOperationIDs.forEach { pendingFullDocumentWrites.removeValue(forKey: $0) } }
        if requiresExactSnapshotAttempt {
            // Exact cleanup attempts established presence and pinned CAS above. Avoid the ordinary
            // create-or-save discovery suspension: a local edit could land during it, and a
            // concurrent deletion must conflict rather than recreate the retired record.
            guard let exactExpectedWorkspaceRevision,
                  let exactExpectedContentDigest
            else {
                throw staleCleanupAttemptError
            }
            guard let writeBaseline = capture.writeBaseline else { throw WorkspacePersistenceFailure(category: .workspaceChanged) }
            let operationIDs = DomainWorkspaceSaveOperationIDs()
            pendingOperationIDs = [operationIDs.working, operationIDs.saved]
            try registerPendingFullDocumentWrite(
                workspaceToSave,
                baseline: writeBaseline,
                operationIDs: pendingOperationIDs,
                permitsLocalDescendants: workspaceToSave == capture.localWorkspace,
                preparedDigest: preparedDocument.contentDigest
            )
            let phasedOutcome = try await domainWorkspaceAuthorityClient.saveFailClosed(
                preparedDocument,
                expectedWorkspaceRevision: exactExpectedWorkspaceRevision,
                expectedContentDigest: exactExpectedContentDigest,
                operationIDs: operationIDs
            )
            if let working = phasedOutcome.working {
                applyDomainAuthorityOutcome(working, workspaceID: workspaceToSave.id, issueClearance: issueClearance)
            }
            if let saved = phasedOutcome.saved {
                applyDomainAuthorityOutcome(saved, workspaceID: workspaceToSave.id, issueClearance: issueClearance)
            }
            guard let finalOutcome = phasedOutcome.finalOutcome else {
                throw NSError(
                    domain: "RepoPrompt.DomainWorkspaceAuthority",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Fail-closed save produced no persistence outcome."]
                )
            }
            outcome = finalOutcome
            workingCommitted = phasedOutcome.workingCommitted
                || (phasedOutcome.working == nil && exactExpectedRevisionState?.dirtyRevision != nil)
        } else {
            let existing = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(workspaceToSave.id)
            #if DEBUG
                await workspaceSaveAfterAuthoritySnapshotHandlerForTesting?(workspaceToSave.id)
            #endif
            try Task.checkCancellation()
            guard self.workspace(withID: workspaceToSave.id) != nil else {
                throw WorkspaceDirectWriteError.workspaceUnavailable
            }
            guard self.workspace(withID: workspaceToSave.id)?.isEphemeral != true else {
                throw WorkspaceDirectWriteError.ephemeralWorkspace
            }
            try validateConsolidationLifecycle(workspaceToSave)
            guard domainAuthoritySaveCaptureIsCurrent(capture) else {
                return try await retryStaleDomainAuthoritySave(
                    proposal: workspace, capture: capture, targetURL: targetURL,
                    preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                    source: source, remainingRetryCount: remainingRetryCount,
                    creationOperationID: creationOperationID, issueClearance: issueClearance,
                    ownedPublicationGeneration: ownedPublicationGeneration, ownSaveFence: ownSaveFence,
                    recaptureActivationGeneration: recaptureActivationGeneration, fieldIntent: fieldIntent,
                    remainingFieldIntentRebases: remainingFieldIntentRebases
                )
            }
            // Last point before this save writes to the authority. A superseded own save bails
            // here; past this point it is never interrupted by its superseding owner.
            guard isOwnSaveFenceCurrent(ownSaveFence, workspaceID: workspaceToSave.id) else {
                throw WorkspacePersistenceFailure(category: .cancelled)
            }
            if let fieldIntent {
                var validated = workspaceToSave
                guard fieldIntent.apply(&validated), validated == workspaceToSave else {
                    throw WorkspacePersistenceFailure(category: .cancelled)
                }
            }
            if let existing {
                // A manager without an accepted authority baseline may save only when its
                // observed local model is exactly the canonical model it just read. Otherwise
                // adopting this revision would rebase an unproven old payload onto newer data.
                if capture.revisions == nil || capture.digest == nil {
                    let canonical = try Self.decodeDomainWorkspaceProjection(
                        documentBytes: existing.document.documentBytes,
                        fileURL: existing.document.fileURL
                    )
                    guard canonical == capture.localWorkspace else {
                        throw WorkspacePersistenceFailure(category: .workspaceChanged)
                    }
                }
                if capture.writeBaseline == nil {
                    applyDomainAuthorityBaseline(
                        workspaceID: workspaceToSave.id,
                        revisions: existing.revisions,
                        digest: existing.document.contentDigest,
                        health: existing.health,
                        catalogRevision: domainWorkspaceCatalogRevision
                    )
                    adoptFullDocumentBaseline(
                        workspaceID: workspaceToSave.id,
                        revisions: existing.revisions,
                        digest: existing.document.contentDigest,
                        fileURL: existing.document.fileURL
                    )
                }
                guard let writeBaseline = fullDocumentWriteBaseline(workspaceID: workspaceToSave.id) else {
                    throw WorkspacePersistenceFailure(category: .workspaceChanged)
                }
                let operationIDs = DomainWorkspaceSaveOperationIDs()
                pendingOperationIDs = [operationIDs.working, operationIDs.saved]
                try registerPendingFullDocumentWrite(
                    workspaceToSave,
                    baseline: writeBaseline,
                    operationIDs: pendingOperationIDs,
                    permitsLocalDescendants: workspaceToSave == capture.localWorkspace,
                    preparedDigest: preparedDocument.contentDigest
                )
                let phased = try await domainWorkspaceAuthorityClient.saveFailClosed(
                    preparedDocument,
                    expectedWorkspaceRevision: writeBaseline.workingRevision,
                    expectedContentDigest: writeBaseline.contentDigest,
                    operationIDs: operationIDs
                )
                // If the save phase is interrupted after this commit, these bytes are this
                // window's own unsaved working state and admission may finish persisting them.
                if let working = phased.working {
                    applyDomainAuthorityOutcome(working, workspaceID: workspaceToSave.id, issueClearance: issueClearance)
                    recordOwnWorkingCommit(
                        working,
                        workspaceID: workspaceToSave.id,
                        publicationGeneration: ownedPublicationGeneration
                    )
                }
                guard let finalOutcome = phased.finalOutcome else {
                    throw WorkspacePersistenceFailure(category: .persistenceFailure)
                }
                outcome = finalOutcome
                workingCommitted = phased.workingCommitted
                    || (phased.working == nil && (capture.revisions ?? existing.revisions).dirtyRevision != nil)
            } else if source == .createWorkspace {
                // Only the explicit new-workspace path may create an authority record. Every
                // ordinary save must fail closed when its UUID is absent; otherwise a stale save
                // that resumes after confirmed deletion would recreate the tombstoned identity.
                outcome = try await domainWorkspaceAuthorityClient.create(
                    workspaceToSave,
                    fileURL: targetURL,
                    operationID: creationOperationID ?? UUID()
                )
            } else {
                throw WorkspaceDirectWriteError.workspaceUnavailable
            }
        }
        if !requiresExactSnapshotAttempt {
            applyDomainAuthorityOutcome(outcome, workspaceID: workspaceToSave.id, issueClearance: issueClearance)
        }
        if source == .createWorkspace, Self.isSuccessfulDomainOutcome(outcome),
           capture.localWorkspace == workspaceToSave,
           fullDocumentAdoptionGenerations[workspaceToSave.id, default: 0] == capture.adoptionGeneration,
           let revisions = outcome.workspace?.revisions ?? outcome.after,
           let digest = outcome.workspace?.document.contentDigest ?? outcome.resultingDigest,
           digest == preparedDocument.contentDigest
        {
            // Explicit creation owns the first full document. No existing record's CAS is borrowed.
            adoptFullDocumentBaseline(workspaceID: workspaceToSave.id, revisions: revisions, digest: digest, fileURL: targetURL)
        }
        updateRecoveryBackupBlock(
            after: outcome,
            workspaceID: workspaceToSave.id,
            draft: capture.localWorkspace,
            stateVersion: capturedStateVersion,
            committedPhase: .saved
        )
        guard Self.isSuccessfulDomainOutcome(outcome) else {
            await refreshCanonicalRootState(workspaceID: workspaceToSave.id)
            let failure = DomainWorkspaceAuthorityOperationError(
                outcome: outcome,
                workingCommitted: workingCommitted
            )
            // Another window's save won the revision check. A field save rebases onto that save,
            // once this window has adopted it, instead of dropping the change.
            guard let fieldIntent, remainingFieldIntentRebases > 0, !requiresExactSnapshotAttempt,
                  outcome.errorCode == .stateConflict, outcome.diagnostic == "workspace_revision_mismatch"
            else { throw failure }
            pendingOperationIDs.forEach { pendingFullDocumentWrites.removeValue(forKey: $0) }
            pendingOperationIDs = []
            do {
                guard let rebased = try await workspaceRebasingFieldIntentAfterConflict(
                    proposal: workspaceToSave, fileURL: targetURL,
                    fieldIntent: fieldIntent, ownSaveFence: ownSaveFence
                ) else { throw failure }
                return try await persistWorkspaceThroughDomainAuthority(
                    rebased,
                    targetURL: targetURL,
                    preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                    source: source,
                    remainingRetryCount: 1,
                    issueClearance: issueClearance,
                    ownedPublicationGeneration: ownedPublicationGeneration,
                    ownSaveFence: ownSaveFence,
                    recaptureActivationGeneration: recaptureActivationGeneration,
                    fieldIntent: fieldIntent,
                    remainingFieldIntentRebases: remainingFieldIntentRebases - 1
                )
            } catch let later as DomainWorkspaceAuthorityOperationError where workingCommitted {
                throw DomainWorkspaceAuthorityOperationError(outcome: later.outcome, workingCommitted: true)
            } catch where workingCommitted {
                // A local refusal after the working phase must not hide that it committed.
                throw failure
            }
        }

        if let index = workspaceIndex(for: workspaceToSave.id),
           workspaces[index] == capture.localWorkspace,
           stateVersionByWorkspaceID[workspaceToSave.id, default: 0] == capturedStateVersion
        {
            var published = workspaces[index]
            published.name = workspaceToSave.name
            published.customStoragePath = workspaceToSave.customStoragePath
            published.isSystemWorkspace = workspaceToSave.isSystemWorkspace
            published.isHiddenInMenus = workspaceToSave.isHiddenInMenus
            if fieldIntent != nil {
                published.dateModified = workspaceToSave.dateModified
            }
            if mergeResult.preservedDiskRepoPaths,
               rootEditGenerationByWorkspaceID[workspace.id, default: 0] == capturedRootEditGeneration
            {
                published.repoPaths = workspaceToSave.repoPaths
            }
            if published != workspaces[index] {
                let previousName = workspaces[index].name
                workspaces[index] = published
                if source == .renameWorkspace {
                    invalidateWorkspaceLocationLabels(workspaceID: workspaceToSave.id, previousName: previousName, name: published.name)
                }
            }
        }
        acknowledgePendingFullDocumentWrite(outcome, workspaceID: workspaceToSave.id)
        WorkspaceFileDecodeCache.shared.invalidate(url: targetURL)
        await refreshCanonicalRootState(workspaceID: workspaceToSave.id)
        workspaceSaveTracer.event(
            "workspaceSave.domain.committed",
            metadata: workspaceSaveMetadata(for: workspaceToSave, source: source),
            url: targetURL
        )
        return DomainAuthoritySaveResult(
            savedStateVersion: capturedStateVersion,
            fileURL: targetURL,
            outcome: outcome,
            ownedPublicationGeneration: ownedPublicationGeneration
        )
    }

    /// Explicit root intent pins bytes and CAS together. It never uses ordinary disk-root merge
    /// or durable replay, and never borrows the cleanup feature's errors or validation policy.
    private func persistRootEditThroughDomainAuthority(
        _ context: RootEditSaveContext,
        source: WorkspaceSaveSource,
        remainingRetryCount: Int = 1
    ) async throws -> (savedStateVersion: Int?, fileURL: URL) {
        guard let client = domainWorkspaceAuthorityClient else { throw rootFailure(.workspaceUnavailable) }
        try Task.checkCancellation()
        guard rootEditIsCurrent(context) else { throw rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation) }
        if let pending = domainWorkingCommitTasks.removeValue(forKey: context.workspaceID) {
            pending.cancel()
            await pending.value
            try Task.checkCancellation()
            guard rootEditIsCurrent(context) else { throw rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation) }
        }
        guard let snapshot = await client.canonicalWorkspaceSnapshot(context.workspaceID) else { throw rootFailure(.workspaceUnavailable) }
        try Task.checkCancellation()
        guard rootEditIsCurrent(context) else { throw rootFailure(.staleInvocation) }
        guard !isOlderDomainRevision(snapshot.revisions, workspaceID: context.workspaceID) else {
            guard remainingRetryCount > 0 else { throw rootFailure(.rootsChanging) }
            return try await persistRootEditThroughDomainAuthority(context, source: source, remainingRetryCount: remainingRetryCount - 1)
        }
        let canonical = try Self.decodeDomainWorkspaceProjection(documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL)
        let rootWriteBaseline = fullDocumentWriteBaseline(workspaceID: context.workspaceID).flatMap { baseline in
            baseline.workingRevision == snapshot.revisions.workingRevision && baseline.contentDigest == snapshot.document.contentDigest ? baseline : nil
        }
        applyDomainAuthorityBaseline(workspaceID: context.workspaceID, revisions: snapshot.revisions, digest: snapshot.document.contentDigest, health: snapshot.health, catalogRevision: domainWorkspaceCatalogRevision)
        observeCanonicalRoots(canonical, revisions: snapshot.revisions)
        guard rootEditIsCurrent(context), let current = workspace(withID: context.workspaceID) else { throw rootFailure(.staleInvocation) }
        guard !current.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        // This action owns roots and its modification date, not unprojected canonical
        // prompt/tab fields or unrelated local edits still owned by ordinary saves.
        var prepared = canonical
        prepared.repoPaths = context.proposedPaths
        prepared.dateModified = current.dateModified
        let revision = snapshot.revisions
        let digest = snapshot.document.contentDigest
        let targetURL = snapshot.document.fileURL
        let version = stateVersionByWorkspaceID[context.workspaceID, default: 0]
        #if DEBUG
            workspaceSaveAttemptCountByWorkspaceIDForTesting[context.workspaceID, default: 0] += 1
            await workspaceSavePreparationDidFinishHandlerForTesting?(context.workspaceID, targetURL, remainingRetryCount)
        #endif
        try Task.checkCancellation()
        guard rootEditIsCurrent(context) else { throw rootFailure(workspace(withID: context.workspaceID) == nil ? .workspaceUnavailable : .staleInvocation) }
        guard workspace(withID: context.workspaceID) == current,
              stateVersionByWorkspaceID[context.workspaceID, default: 0] == version,
              domainWorkspaceRevisionsByID[context.workspaceID] == revision,
              domainWorkspaceDigestsByID[context.workspaceID] == digest
        else {
            guard remainingRetryCount > 0 else { throw rootFailure(.rootsChanging) }
            return try await persistRootEditThroughDomainAuthority(context, source: source, remainingRetryCount: remainingRetryCount - 1)
        }
        try validateConsolidationLifecycle(prepared)
        let operationIDs = DomainWorkspaceSaveOperationIDs()
        if let rootWriteBaseline {
            // A root patch may advance already-adopted whole-model ancestry while retaining a
            // legitimate local draft. A fresh but unadopted peer snapshot cannot receive credit.
            try registerPendingFullDocumentWrite(prepared, baseline: rootWriteBaseline, operationIDs: [operationIDs.working, operationIDs.saved], permitsLocalDescendants: true)
        }
        defer {
            pendingFullDocumentWrites.removeValue(forKey: operationIDs.working)
            pendingFullDocumentWrites.removeValue(forKey: operationIDs.saved)
        }
        let phased = try await client.saveFailClosed(
            prepared,
            fileURL: targetURL,
            expectedWorkspaceRevision: revision.workingRevision,
            expectedContentDigest: digest,
            operationIDs: operationIDs
        )
        let issueClearance = DomainAuthorityIssueClearance(issueID: context.issueIDAtStart)
        if let working = phased.working {
            applyDomainAuthorityOutcome(working, workspaceID: context.workspaceID, issueClearance: issueClearance)
        }
        if let saved = phased.saved {
            applyDomainAuthorityOutcome(saved, workspaceID: context.workspaceID, issueClearance: issueClearance)
        }
        guard let outcome = phased.finalOutcome else { throw rootFailure(.workspaceUnavailable) }
        guard Self.isSuccessfulDomainOutcome(outcome) else {
            throw DomainWorkspaceAuthorityOperationError(
                outcome: outcome,
                workingCommitted: phased.workingCommitted || (phased.working == nil && revision.dirtyRevision != nil)
            )
        }
        // The caller resolves canonical roots even on cancellation/failure. Never publish the
        // captured proposal or its baseline here after an inter-actor command suspension.
        WorkspaceFileDecodeCache.shared.invalidate(url: targetURL)
        workspaceSaveTracer.event("workspaceSave.domain.committed", metadata: workspaceSaveMetadata(for: prepared, source: source), url: targetURL)
        // Only a fully represented local model can acknowledge its whole-state version.
        return (savedStateVersion: prepared == current ? version : nil, fileURL: targetURL)
    }

    // File I/O queue removed - now using async/await for non-blocking operations

    /// Persists a workspace to disk and returns the final file URL.
    /// Async version for non-blocking disk I/O using shared disk writer
    ///
    /// - Throws: `JSONEncoder` / `FileManager` errors.
    /// Async version for non-blocking disk I/O using shared disk writer
    func saveWorkspaceToFileAsync(
        _ workspace: WorkspaceModel,
        preserveDiskRepoPathsIfUnchangedSinceBaseline: Bool = true,
        source: WorkspaceSaveSource = .directUnknown,
        rootEditContext: RootEditSaveContext? = nil,
        fieldIntent: WorkspaceSaveFieldIntent? = nil
    ) async throws -> URL {
        let targetURL = workspaceFileURL(for: workspace)
        guard !workspace.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        guard !agentAdmissionRecoveryOwnsWorkspace(workspace.id) else {
            throw WorkspacePersistenceFailure(category: .durabilityUncertain)
        }
        if domainWorkspaceAuthorityClient != nil {
            if let rootEditContext {
                let result = try await persistRootEditThroughDomainAuthority(rootEditContext, source: source)
                if let savedVersion = result.savedStateVersion {
                    lastSavedVersionByWorkspaceID[workspace.id] = max(lastSavedVersionByWorkspaceID[workspace.id, default: -1], savedVersion)
                }
                return result.fileURL
            }
            let result = try await persistWorkspaceThroughDomainAuthority(
                workspace,
                targetURL: targetURL,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline,
                source: source,
                remainingRetryCount: 1,
                fieldIntent: fieldIntent,
                remainingFieldIntentRebases: fieldIntent == nil ? 0 : Self.fieldIntentRebaseLimit
            )
            lastSavedVersionByWorkspaceID[workspace.id] = result.savedStateVersion
            return result.fileURL
        }
        let capturedStateVersion = stateVersionByWorkspaceID[workspace.id, default: 0]
        await workspaceDiskWriter.flush(url: targetURL)
        if let rootEditContext {
            try Task.checkCancellation()
            guard rootEditIsCurrent(rootEditContext) else { throw rootFailure(.staleInvocation) }
        }

        var workspaceToSave = workspace
        if preserveDiskRepoPathsIfUnchangedSinceBaseline,
           FileManager.default.fileExists(atPath: targetURL.path)
        {
            let diskWorkspace = try? Self.loadWorkspaceFromFile(at: targetURL, scheduleNormalizationWriteback: false)
            let mergeResult = Self.workspaceForSavePreservingDiskRepoPaths(
                current: workspace,
                diskWorkspace: diskWorkspace,
                lastSyncedRepoPaths: lastSyncedRepoPathsByWorkspaceID[workspace.id],
                modificationDate: workspace.dateModified
            )
            workspaceToSave = mergeResult.workspace
            if mergeResult.preservedDiskRepoPaths,
               let index = workspaceIndex(for: workspace.id),
               !hasLocalRepoPathEdit(for: workspaces[index])
            {
                workspaces[index].repoPaths = workspaceToSave.repoPaths
            }
        }

        let latestStateVersion = stateVersionByWorkspaceID[workspace.id, default: 0]
        if latestStateVersion != capturedStateVersion,
           let index = workspaceIndex(for: workspace.id)
        {
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSave.direct.stalePayload.retry",
                    fields: [
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "capturedVersion": "\(capturedStateVersion)",
                        "latestVersion": "\(latestStateVersion)"
                    ]
                )
            #endif
            return try await saveWorkspaceToFileAsync(workspaces[index], preserveDiskRepoPathsIfUnchangedSinceBaseline: preserveDiskRepoPathsIfUnchangedSinceBaseline, source: source, rootEditContext: rootEditContext)
        }

        let changesConsolidationLifecycle = source == .duplicateCleanupCanonicalMerge
            || source == .duplicateCleanupRetireDuplicate
            || source == .consolidatedWorkspaceRestore
        if !changesConsolidationLifecycle {
            try validateConsolidationLifecycle(workspaceToSave)
        }

        let metadata = workspaceSaveMetadata(for: workspaceToSave, source: source)
        workspaceSaveTracer.event("workspaceSave.direct.enqueue", metadata: metadata, url: targetURL)
        let finalURL = try await saveWorkspaceToFileAsync(workspaceToSave, baseRoot: currentBaseRoot, metadata: metadata)
        if let rootEditContext, !rootEditIsCurrent(rootEditContext) {
            throw rootFailure(.staleInvocation)
        }
        recordRepoPathBaseline(for: workspaceToSave)
        return finalURL
    }

    func saveWorkspaceToFileAsync(
        _ workspace: WorkspaceModel,
        baseRoot: URL,
        metadata: WorkspaceSavePayloadMetadata? = nil
    ) async throws -> URL {
        let finalURL = workspaceFileURL(for: workspace, baseRoot: baseRoot)
        guard !workspace.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        guard domainWorkspaceAuthorityClient == nil else {
            workspaceSaveTracer.event(
                "workspaceSave.direct.denied",
                metadata: metadata ?? workspaceSaveMetadata(for: workspace, source: .directUnknown),
                url: finalURL,
                extra: ["reason": "domain_authority_required"]
            )
            throw WorkspaceDirectWriteError.domainAuthorityRequired
        }

        // Encode JSON only after the authority check so a denied writer has no side effects.
        let encoded = try JSONEncoder().encode(workspace)
        _ = try ensureWorkspaceDirectoryExists(for: workspace, baseRoot: baseRoot)

        // Enqueue write to shared disk writer for serialization; the receipt carries a refusal to
        // discard an unreadable original without a recovery backup back to this caller (#335).
        WorkspaceFileDecodeCache.shared.invalidate(url: finalURL)
        let receipt = await workspaceDiskWriter.enqueueWorkspaceAwaitingReceipt(
            data: encoded,
            url: finalURL,
            metadata: metadata
        )
        if case let .failed(failure) = receipt {
            if let blocked = failure.error as? WorkspaceRecoveryBackupBlockedError {
                recordRecoveryBackupBlock(
                    workspaceID: workspace.id,
                    draft: workspace,
                    stateVersion: stateVersionByWorkspaceID[workspace.id, default: 0],
                    reason: blocked.reason,
                    phase: .saved
                )
                throw blocked
            }
            throw failure.error
        }

        return finalURL
    }

    /// Synchronous workspace write used by focused tests and direct save paths.
    func saveWorkspaceToFile(_ workspace: WorkspaceModel, source: WorkspaceSaveSource = .directUnknown) throws -> URL {
        let finalURL = workspaceFileURL(for: workspace)
        guard !workspace.isEphemeral else { throw WorkspaceDirectWriteError.ephemeralWorkspace }
        guard domainWorkspaceAuthorityClient == nil else {
            throw NSError(
                domain: "RepoPrompt.DomainWorkspaceAuthority",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Synchronous workspace writes are disabled for runtime-owned managers"]
            )
        }
        // Encode JSON and prepare file path
        let encoded = try JSONEncoder().encode(workspace)
        _ = try ensureWorkspaceDirectoryExists(for: workspace)
        let metadata = workspaceSaveMetadata(for: workspace, source: source)

        // Write synchronously for direct save paths. The replacement refuses to discard an
        // unreadable original that has no verified recovery backup (#335).
        WorkspaceFileDecodeCache.shared.invalidate(url: finalURL)
        workspaceSaveTracer.event("workspaceSave.syncWrite.begin", metadata: metadata, url: finalURL)
        do {
            try WorkspaceUnreadableDocumentBackup.replaceDocument(encoded, at: finalURL)
            workspaceSaveTracer.event("workspaceSave.syncWrite.success", metadata: metadata, url: finalURL)
        } catch {
            workspaceSaveTracer.event("workspaceSave.syncWrite.failure", metadata: metadata, url: finalURL, extra: ["error": error.localizedDescription])
            throw error
        }

        return finalURL
    }

    /// The recovery-backup refusal carried by a disk-writer receipt, if that is why it failed.
    /// Other write failures keep their existing handling.
    nonisolated static func recoveryBackupBlock(in receipt: WorkspaceDiskWriteOutcome) -> WorkspaceRecoveryBackupBlockedError? {
        guard case let .failed(failure) = receipt else { return nil }
        return failure.error as? WorkspaceRecoveryBackupBlockedError
    }

    /// True when this build cannot represent every compose tab in `documentBytes`, or cannot
    /// decode the document at all. Used by the recovery-backup guard (#335); not main-actor bound.
    nonisolated static func workspaceDocumentDecodesLossily(documentBytes: Data) -> Bool {
        guard let decoded = try? WorkspaceFileDecodeCache.decodeWorkspace(documentBytes: documentBytes) else {
            return true
        }
        return decoded.workspace.composeTabsDecodeWasLossy
    }

    nonisolated static func decodeDomainWorkspaceProjection(
        documentBytes: Data,
        fileURL: URL,
        preserveUnreadableDocument: Bool = true
    ) throws -> WorkspaceModel {
        #if DEBUG
            let workspace = try WorkspaceProjectionDecodeDiagnostics.measure(inputBytes: documentBytes.count) {
                try WorkspaceFileDecodeCache.decodeWorkspace(documentBytes: documentBytes).workspace
            }
        #else
            let workspace = try WorkspaceFileDecodeCache.decodeWorkspace(documentBytes: documentBytes).workspace
        #endif
        // The domain authority re-writes this document from the projected value, so the original
        // bytes must be preserved here, before any projection consumer can commit a lossy copy.
        if preserveUnreadableDocument {
            WorkspaceUnreadableDocumentBackup.preserveIfNeeded(
                documentBytes: documentBytes,
                documentURL: fileURL,
                droppedComposeTabCount: workspace.composeTabsDroppedDuringDecode
            )
        }
        return workspace
    }

    nonisolated static func loadWorkspaceFromFileResult(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) throws -> WorkspaceFileLoadResult {
        try AppProfileLocations.current.validateMetadataFile(fileURL)
        let cachedResult = try WorkspaceFileDecodeCache.shared.loadWorkspace(at: fileURL)
        if let customRoot = cachedResult.workspace.customStoragePath {
            try AppProfileLocations.current.validateCustomWorkspaceDirectory(customRoot)
        }
        let normalizationSaveTask: Task<Void, Never>?
        // A lossy decode never writes itself back on its own: the normalized value would replace
        // tabs this build could not read. The original bytes were preserved at decode time, and
        // an explicit user save remains possible.
        if scheduleNormalizationWriteback,
           !cachedResult.workspace.isEphemeral,
           !cachedResult.workspace.composeTabsDecodeWasLossy,
           cachedResult.normalizationRequiresSave,
           WorkspaceFileDecodeCache.shared.claimNormalizationSave(for: cachedResult.cacheKey)
        {
            let workspaceToSave = cachedResult.workspace
            let saveURL = URL(fileURLWithPath: cachedResult.cacheKey.standardizedPath)
            let cacheKey = cachedResult.cacheKey
            normalizationSaveTask = Task.detached(priority: .utility) {
                do {
                    guard WorkspaceFileDecodeCache.shared.isNormalizationSaveClaimed(for: cacheKey),
                          let currentKey = try? WorkspaceFileDecodeCache.shared.metadataKey(for: saveURL),
                          currentKey == cacheKey
                    else {
                        WorkspaceFileDecodeCache.shared.finishNormalizationSave(for: cacheKey)
                        return
                    }
                    let encoded = try JSONEncoder().encode(workspaceToSave)
                    let metadata = WorkspaceManagerViewModel.metadata(for: workspaceToSave, source: .normalizationWriteback)
                    _ = await workspaceDiskWriter.writeNormalizationIfUnchanged(
                        data: encoded,
                        url: saveURL,
                        expectedFileSize: cacheKey.fileSize,
                        expectedModificationDate: cacheKey.modificationDate,
                        metadata: metadata
                    )
                } catch {
                    print("💾 Failed to persist normalized workspace \(saveURL.lastPathComponent): \(error)")
                }
                WorkspaceFileDecodeCache.shared.finishNormalizationSave(for: cacheKey)
            }
        } else {
            normalizationSaveTask = nil
        }

        return WorkspaceFileLoadResult(
            workspace: cachedResult.workspace,
            cacheHit: cachedResult.cacheHit,
            composeTabsNormalized: cachedResult.composeTabsNormalized,
            normalizationSaveTask: normalizationSaveTask
        )
    }

    nonisolated static func loadPersistedWorkspaceFromFileResult(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) throws -> WorkspaceFileLoadResult? {
        let result = try loadWorkspaceFromFileResult(
            at: fileURL,
            scheduleNormalizationWriteback: scheduleNormalizationWriteback,
            workspaceDiskWriter: workspaceDiskWriter
        )
        return result.workspace.isEphemeral ? nil : result
    }

    nonisolated static func loadPersistedWorkspaceFromFile(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) throws -> WorkspaceModel? {
        try loadPersistedWorkspaceFromFileResult(
            at: fileURL,
            scheduleNormalizationWriteback: scheduleNormalizationWriteback,
            workspaceDiskWriter: workspaceDiskWriter
        )?.workspace
    }

    nonisolated static func loadWorkspaceFromFile(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) throws -> WorkspaceModel {
        try loadWorkspaceFromFileResult(
            at: fileURL,
            scheduleNormalizationWriteback: scheduleNormalizationWriteback,
            workspaceDiskWriter: workspaceDiskWriter
        ).workspace
    }

    nonisolated static func loadWorkspaceFromFileAsync(
        at fileURL: URL,
        scheduleNormalizationWriteback: Bool,
        workspaceDiskWriter: WorkspaceDiskWriter<WorkspaceAppDiskWritePolicy> = WorkspaceDiskWriterComposition.processWriter
    ) async throws -> WorkspaceModel {
        try await Task.detached(priority: .utility) {
            try Self.loadWorkspaceFromFile(
                at: fileURL,
                scheduleNormalizationWriteback: scheduleNormalizationWriteback,
                workspaceDiskWriter: workspaceDiskWriter
            )
        }.value
    }

    /// Async version for directory creation with race condition handling
    func ensureWorkspaceDirectoryExists(for workspace: WorkspaceModel) throws -> URL {
        try ensureWorkspaceDirectoryExists(for: workspace, baseRoot: currentBaseRoot)
    }

    nonisolated func ensureWorkspaceDirectoryExists(for workspace: WorkspaceModel, baseRoot: URL) throws -> URL {
        let dir = workspaceDirectory(for: workspace, baseRoot: baseRoot)
        try AppProfileLocations.current.validateMetadataFile(dir)
        let chats = chatsFolder(for: workspace, baseRoot: baseRoot)
        let fm = FileManager.default

        // Create the main directory if missing
        if !fm.fileExists(atPath: dir.path) {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch CocoaError.fileWriteFileExists {
                // Directory was created concurrently; safe to ignore
            }
        }

        // Create the Chats sub-directory if missing
        if !fm.fileExists(atPath: chats.path) {
            do {
                try fm.createDirectory(at: chats, withIntermediateDirectories: true)
            } catch CocoaError.fileWriteFileExists {
                // Directory was created concurrently; safe to ignore
            }
        }

        return dir
    }

    // MARK: - Reset to Default

    func resetGlobalStorageToDefault(migrate: Bool = true) throws {
        guard let currentGlobal = globalCustomStorageURL else {
            print("Already using default storage.")
            return
        }

        try AppProfileLocations.current.validateMetadataFile(currentGlobal)
        try AppProfileLocations.current.validateMetadataFile(defaultWorkspaceRoot())
        for ws in workspaces {
            let oldFolder = currentGlobal.appendingPathComponent(directoryName(for: ws))
            let newFolder = defaultWorkspaceRoot().appendingPathComponent(directoryName(for: ws))

            if !FileManager.default.fileExists(atPath: newFolder.path) {
                try FileManager.default.createDirectory(
                    at: newFolder,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            }

            if FileManager.default.fileExists(atPath: oldFolder.path) {
                if migrate {
                    try moveFolderContents(from: oldFolder, to: newFolder)
                }
                try? FileManager.default.removeItem(at: oldFolder)
            }

            if let idx = workspaces.firstIndex(where: { $0.id == ws.id }) {
                workspaces[idx].customStoragePath = nil
            }
        }
        globalCustomStorageURL = nil

        // Schedule async index save
        Task {
            await rebuildAndSaveIndexAsync()
        }
    }

    private func moveFolderContents(from oldFolder: URL, to newFolder: URL) throws {
        try AppProfileLocations.current.validateMetadataFile(oldFolder)
        try AppProfileLocations.current.validateMetadataFile(newFolder)
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(atPath: oldFolder.path)
        for item in items {
            let srcURL = oldFolder.appendingPathComponent(item)
            let dstURL = newFolder.appendingPathComponent(item)
            try AppProfileLocations.current.validateMetadataFile(srcURL)
            try AppProfileLocations.current.validateMetadataFile(dstURL)
            if fm.fileExists(atPath: dstURL.path) {
                try fm.removeItem(at: dstURL)
            }
            try fm.moveItem(at: srcURL, to: dstURL)
        }
    }
}
