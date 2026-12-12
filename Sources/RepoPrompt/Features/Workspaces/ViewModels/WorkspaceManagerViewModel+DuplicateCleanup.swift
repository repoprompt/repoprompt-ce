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
    // MARK: - Duplicate Workspace Cleanup

    private struct WorkspaceDuplicateWindowSnapshot: Equatable {
        let windowID: Int
        let workspaceID: UUID
        let hasActiveWork: Bool
        let isFocused: Bool
    }

    private struct WorkspaceDuplicateGroupPlan {
        let normalizedRepoPaths: [String]
        let workspaces: [WorkspaceModel]
        let canonical: WorkspaceModel
        let duplicates: [WorkspaceModel]
        let summary: WorkspaceDuplicateGroupSummary
    }

    private struct WorkspaceDuplicateDeletionDecision: Equatable {
        let deletableWorkspaceIDs: Set<UUID>
        let skippedWorkspaceIDs: Set<UUID>
    }

    private var duplicateCleanupExcludedWorkspaceIDs: Set<UUID> {
        pendingConsolidatedRestoreIDs.union(acceptedCatalogMembership?.unavailable ?? [])
    }

    @MainActor
    func duplicateWorkspaceGroups(windowStates: (any WorkspaceWindowRegistry)? = nil) -> [WorkspaceDuplicateGroupSummary] {
        let windowStates = windowStates ?? resolvedWindowRegistry
        let windowSnapshots = Self.duplicateWindowSnapshots(from: windowStates)
        return Self.duplicateWorkspaceGroupPlans(
            workspaces: workspaces,
            windowSnapshots: windowSnapshots,
            excludingWorkspaceIDs: duplicateCleanupExcludedWorkspaceIDs
        ).map(\.summary)
    }

    @MainActor
    func consolidateDuplicateWorkspaces(windowStates: (any WorkspaceWindowRegistry)? = nil) async -> WorkspaceDuplicateCleanupResult {
        let windowStates = windowStates ?? resolvedWindowRegistry
        let initialWindowSnapshots = Self.duplicateWindowSnapshots(from: windowStates)
        var initialPlans = Self.duplicateWorkspaceGroupPlans(
            workspaces: workspaces,
            windowSnapshots: initialWindowSnapshots,
            excludingWorkspaceIDs: duplicateCleanupExcludedWorkspaceIDs
        )
        var groupsDetected = initialPlans.count
        guard !initialPlans.isEmpty else {
            return WorkspaceDuplicateCleanupResult(
                groupsDetected: 0,
                groupsConsolidated: 0,
                reassignedWindowIDs: [],
                retiredWorkspaceIDs: [],
                skipped: [],
                backupURL: nil
            )
        }

        // Cached groups only establish whether cleanup has work. Validate authority before any
        // backup, save, or window reassignment; a first-observed decode failure is not removal.
        if domainWorkspaceAuthorityClient != nil {
            do {
                try await refreshDuplicateCleanupAuthorityProjection()
            } catch {
                if !(error is DuplicateCleanupCatalogRejected || error is DuplicateCleanupClassificationSuperseded) {
                    reportDomainProjectionFailure(error)
                }
                let skipped = initialPlans.flatMap { plan in
                    plan.duplicates.map { duplicate in
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "authority_snapshot_unavailable: \(error.localizedDescription)"
                        )
                    }
                }
                return WorkspaceDuplicateCleanupResult(
                    groupsDetected: groupsDetected,
                    groupsConsolidated: 0,
                    reassignedWindowIDs: [],
                    retiredWorkspaceIDs: [],
                    skipped: skipped,
                    backupURL: nil
                )
            }
            initialPlans = Self.duplicateWorkspaceGroupPlans(
                workspaces: workspaces,
                windowSnapshots: Self.duplicateWindowSnapshots(from: windowStates),
                excludingWorkspaceIDs: duplicateCleanupExcludedWorkspaceIDs
            )
            groupsDetected = initialPlans.count
            guard !initialPlans.isEmpty else {
                return WorkspaceDuplicateCleanupResult(
                    groupsDetected: 0,
                    groupsConsolidated: 0,
                    reassignedWindowIDs: [],
                    retiredWorkspaceIDs: [],
                    skipped: [],
                    backupURL: nil
                )
            }
        }

        let backupURL: URL
        do {
            #if DEBUG
                let backupDirectoryURL = duplicateCleanupBackupDirectoryOverrideForTesting
            #else
                let backupDirectoryURL: URL? = nil
            #endif
            backupURL = try Self.writeDuplicateCleanupBackup(
                for: initialPlans,
                directoryURL: backupDirectoryURL
            )
        } catch {
            let skipped = initialPlans.flatMap { plan in
                plan.duplicates.map { duplicate in
                    WorkspaceDuplicateCleanupSkippedItem(
                        workspaceID: duplicate.id,
                        workspaceName: duplicate.name,
                        windowID: nil,
                        reason: "backup_failed: \(error.localizedDescription)"
                    )
                }
            }
            return WorkspaceDuplicateCleanupResult(
                groupsDetected: groupsDetected,
                groupsConsolidated: 0,
                reassignedWindowIDs: [],
                retiredWorkspaceIDs: [],
                skipped: skipped,
                backupURL: nil
            )
        }

        var reassignedWindowIDs: Set<Int> = []
        var retiredWorkspaceIDs: Set<UUID> = []
        var skipped: [WorkspaceDuplicateCleanupSkippedItem] = []
        var protectedWorkspaceIDs: Set<UUID> = []

        for plan in initialPlans {
            let canonical = plan.canonical
            let duplicateIDs = Set(plan.duplicates.map(\.id))
            let duplicateWindows = (windowStates?.workspaceWindowHosts ?? []).filter { window in
                guard let activeID = window.workspaceManager.activeWorkspace?.id else { return false }
                return duplicateIDs.contains(activeID)
            }

            for window in duplicateWindows {
                guard let activeWorkspace = window.workspaceManager.activeWorkspace,
                      duplicateIDs.contains(activeWorkspace.id) else { continue }
                if window.hasActiveWorkPreventingDuplicateCleanup() {
                    protectedWorkspaceIDs.insert(activeWorkspace.id)
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: activeWorkspace.id,
                            workspaceName: activeWorkspace.name,
                            windowID: window.windowID,
                            reason: "active_work"
                        )
                    )
                    continue
                }

                await window.workspaceManager.pollAndSaveStateAsync(source: .duplicateCleanupPreSwitch)
                let switchResult = await window.workspaceManager.requestWorkspaceSwitch(to: canonical, saveState: true)
                if switchResult.didSwitch {
                    reassignedWindowIDs.insert(window.windowID)
                } else {
                    protectedWorkspaceIDs.insert(activeWorkspace.id)
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: activeWorkspace.id,
                            workspaceName: activeWorkspace.name,
                            windowID: window.windowID,
                            reason: switchResult.message ?? "switch_failed"
                        )
                    )
                }
            }
        }

        if domainWorkspaceAuthorityClient != nil {
            do {
                // Window switches await authority writes; validate again before retiring members.
                try await refreshDuplicateCleanupAuthorityProjection()
            } catch {
                // The boundary already reported invalid catalogs; closing/cancellation is not an error.
                if !(error is DuplicateCleanupCatalogRejected || error is DuplicateCleanupClassificationSuperseded) {
                    reportDomainProjectionFailure(error)
                }
                for plan in initialPlans {
                    for duplicate in plan.duplicates {
                        skipped.append(
                            WorkspaceDuplicateCleanupSkippedItem(
                                workspaceID: duplicate.id,
                                workspaceName: duplicate.name,
                                windowID: nil,
                                reason: "authority_snapshot_unavailable: \(error.localizedDescription)"
                            )
                        )
                    }
                }
                return WorkspaceDuplicateCleanupResult(
                    groupsDetected: groupsDetected,
                    groupsConsolidated: 0,
                    reassignedWindowIDs: reassignedWindowIDs.sorted(),
                    retiredWorkspaceIDs: [],
                    skipped: Self.deduplicatedSkippedItems(skipped),
                    backupURL: backupURL
                )
            }
        } else {
            let diskSnapshot = await loadWorkspaceSnapshotFromDisk()
            if !diskSnapshot.isEmpty {
                let localProjection = Self.preservingLocalEphemeralWorkspaces(
                    in: diskSnapshot,
                    currentWorkspaces: workspaces
                )
                let lifecycleProjection = agentSessionProjectionReconciler?(
                    localProjection,
                    workspaces,
                    [:]
                )
                workspaces = lifecycleProjection?.workspaces ?? localProjection
            }
        }

        let activeWorkspaceIDs = Set((windowStates?.workspaceWindowHosts ?? []).compactMap { $0.workspaceManager.activeWorkspace?.id })
        let postSwitchWindowSnapshots = Self.duplicateWindowSnapshots(from: windowStates)
        let postSwitchPlans = Self.duplicateWorkspaceGroupPlans(
            workspaces: workspaces,
            windowSnapshots: postSwitchWindowSnapshots,
            excludingWorkspaceIDs: duplicateCleanupExcludedWorkspaceIDs
        )
        let postSwitchPlansByRoot = Dictionary(
            uniqueKeysWithValues: postSwitchPlans.map {
                (WorkspaceRootSetKey(paths: $0.normalizedRepoPaths), $0)
            }
        )
        let stablePostSwitchPlans = initialPlans.compactMap { initialPlan -> WorkspaceDuplicateGroupPlan? in
            let key = WorkspaceRootSetKey(paths: initialPlan.normalizedRepoPaths)
            guard let postSwitchPlan = postSwitchPlansByRoot[key],
                  Set(postSwitchPlan.workspaces.map(\.id)) == Set(initialPlan.workspaces.map(\.id))
            else {
                for duplicate in initialPlan.duplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "group_changed"
                        )
                    )
                }
                return nil
            }
            return postSwitchPlan
        }

        let retirementClaim = workspaceActivityCoordinator.claimDeletion(
            workspaceIDs: Set(stablePostSwitchPlans.flatMap { $0.duplicates.map(\.id) })
        )
        protectedWorkspaceIDs.formUnion(retirementClaim.blockedReasonsByWorkspaceID.keys)
        defer { workspaceActivityCoordinator.releaseDeletion(retirementClaim.lease) }
        for workspaceID in retirementClaim.lease.workspaceIDs {
            for window in windowStates?.workspaceWindowHosts ?? [] {
                await window.drainTrackedAutosaves(for: workspaceID)
            }
        }

        var groupsConsolidated = 0
        for plan in stablePostSwitchPlans {
            guard let canonicalIndex = workspaceIndex(for: plan.canonical.id) else {
                for duplicate in plan.duplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "canonical_missing"
                        )
                    )
                }
                continue
            }

            let decision = Self.duplicateDeletionDecision(
                duplicateWorkspaceIDs: Set(plan.duplicates.map(\.id)),
                protectedWorkspaceIDs: protectedWorkspaceIDs,
                activeWorkspaceIDs: activeWorkspaceIDs
            )
            let duplicatesToMerge = plan.duplicates.filter { decision.deletableWorkspaceIDs.contains($0.id) }
            guard !duplicatesToMerge.isEmpty else {
                for duplicate in plan.duplicates where decision.skippedWorkspaceIDs.contains(duplicate.id) {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: activeWorkspaceIDs.contains(duplicate.id) ? "still_active" : "protected"
                        )
                    )
                }
                continue
            }

            let activeWorkspaceIDsBeforeCommit = Set(
                (windowStates?.workspaceWindowHosts ?? []).compactMap { $0.workspaceManager.activeWorkspace?.id }
            )
            let commitDuplicates = duplicatesToMerge.filter { duplicate in
                let stillActive = activeWorkspaceIDsBeforeCommit.contains(duplicate.id)
                if stillActive {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "still_active"
                        )
                    )
                }
                return !stillActive
            }
            guard !commitDuplicates.isEmpty else { continue }

            let canonicalBeforeMerge = workspaces[canonicalIndex]
            var sidecarReadyDuplicates: [WorkspaceModel] = []
            for duplicate in commitDuplicates {
                let agentBatch: WorkspaceSessionSidecarPreparedBatch?
                let chatBatch: WorkspaceSessionSidecarPreparedBatch?
                do {
                    agentBatch = try await AgentSessionDataService.shared.prepareWorkspaceSessionRehome(
                        from: duplicate,
                        to: canonicalBeforeMerge
                    )
                    chatBatch = try await ChatDataService.prepareWorkspaceSessionRehome(
                        from: duplicate,
                        to: canonicalBeforeMerge
                    )
                } catch {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "sidecar_preflight_failed: \(error.localizedDescription)"
                        )
                    )
                    continue
                }
                var committedAgentBatch: WorkspaceSessionSidecarPreparedBatch?
                do {
                    if let agentBatch {
                        try await AgentSessionDataService.shared.commitWorkspaceSessionRehome(agentBatch)
                        committedAgentBatch = agentBatch
                    }
                    if let chatBatch {
                        try await ChatDataService.commitWorkspaceSessionRehome(chatBatch)
                    }
                    sidecarReadyDuplicates.append(duplicate)
                } catch {
                    // Both families preflight before either writes, but they still commit serially,
                    // so a Chat rejection arrives once the Agent files are already published.
                    // Withdrawing them before this duplicate is reported as skipped is what stops the
                    // canonical workspace from advertising rehomed Agent sessions whose Chat
                    // counterparts stayed behind -- a state whose still-deletable duplicate holds the
                    // only copy of the history that did not come across.
                    var reason = "sidecar_migration_failed: \(error.localizedDescription)"
                    if let committedAgentBatch {
                        let unresolved = await AgentSessionDataService.shared
                            .rollbackWorkspaceSessionRehome(committedAgentBatch)
                        if !unresolved.isEmpty {
                            reason = "sidecar_migration_partial: \(error.localizedDescription)"
                                + " (\(unresolved.count) rehomed Agent session file(s) could not be withdrawn)"
                        }
                    }
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: reason
                        )
                    )
                }
            }
            guard !sidecarReadyDuplicates.isEmpty else { continue }
            let preparedWorkspaceIDs = Set(sidecarReadyDuplicates.map(\.id))
                .union([canonicalBeforeMerge.id])
            guard duplicateCleanupExcludedWorkspaceIDs.isDisjoint(with: preparedWorkspaceIDs) else {
                for duplicate in sidecarReadyDuplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "workspace_dirty_or_restoring"
                        )
                    )
                }
                continue
            }
            guard let commitCanonicalIndex = workspaceIndex(for: canonicalBeforeMerge.id),
                  workspaces[commitCanonicalIndex] == canonicalBeforeMerge
            else {
                for duplicate in sidecarReadyDuplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "canonical_changed"
                        )
                    )
                }
                continue
            }

            let merged = Self.mergedCanonicalWorkspace(
                canonical: canonicalBeforeMerge,
                duplicates: sidecarReadyDuplicates
            )
            // `saveWorkspaceToFileAsync` suppresses the originating window's authority echo using
            // this manager's current model. Publish the exact outbound value before the await so the
            // bridge cannot cache the old model under the new authoritative digest.
            workspaces[commitCanonicalIndex] = merged

            do {
                await workspaceDiskWriter.flush(url: workspaceFileURL(for: canonicalBeforeMerge))
                for duplicate in sidecarReadyDuplicates {
                    await workspaceDiskWriter.flush(url: workspaceFileURL(for: duplicate))
                }
                guard workspace(withID: merged.id) == merged else {
                    throw NSError(
                        domain: "WorkspaceDuplicateCleanup",
                        code: 6,
                        userInfo: [NSLocalizedDescriptionKey: "Canonical workspace changed before merge commit."]
                    )
                }
                let mergedURL = try await saveWorkspaceToFileAsync(merged, preserveDiskRepoPathsIfUnchangedSinceBaseline: false, source: .duplicateCleanupCanonicalMerge)
                await workspaceDiskWriter.flush(url: mergedURL)
            } catch {
                if domainWorkspaceAuthorityClient != nil {
                    _ = await reconcileDuplicateCleanupAuthorityAfterFailedSave()
                } else if let rollbackIndex = workspaceIndex(for: canonicalBeforeMerge.id),
                          workspaces[rollbackIndex] == merged
                {
                    workspaces[rollbackIndex] = canonicalBeforeMerge
                }
                for duplicate in sidecarReadyDuplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: Self.duplicateCleanupPersistenceFailureReason(error)
                        )
                    )
                }
                continue
            }

            guard workspaceIndex(for: plan.canonical.id) != nil else {
                for duplicate in sidecarReadyDuplicates {
                    skipped.append(
                        WorkspaceDuplicateCleanupSkippedItem(
                            workspaceID: duplicate.id,
                            workspaceName: duplicate.name,
                            windowID: nil,
                            reason: "canonical_missing"
                        )
                    )
                }
                continue
            }
            var retiredInGroup: Set<UUID> = []
            for duplicate in sidecarReadyDuplicates {
                if domainWorkspaceAuthorityClient != nil {
                    do {
                        try await persistDuplicateWorkspaceRetirement(
                            duplicate,
                            into: merged.id
                        )
                    } catch {
                        skipped.append(
                            WorkspaceDuplicateCleanupSkippedItem(
                                workspaceID: duplicate.id,
                                workspaceName: duplicate.name,
                                windowID: nil,
                                reason: Self.duplicateCleanupPersistenceFailureReason(error)
                            )
                        )
                        continue
                    }
                } else {
                    await preserveDuplicateWorkspaceStorage(duplicate)
                }
                retiredInGroup.insert(duplicate.id)
            }
            if domainWorkspaceAuthorityClient == nil {
                workspaces.removeAll { retiredInGroup.contains($0.id) }
            }
            retiredWorkspaceIDs.formUnion(retiredInGroup)
            if retiredInGroup == Set(plan.duplicates.map(\.id)) {
                groupsConsolidated += 1
            }

            for duplicate in plan.duplicates where decision.skippedWorkspaceIDs.contains(duplicate.id) {
                skipped.append(
                    WorkspaceDuplicateCleanupSkippedItem(
                        workspaceID: duplicate.id,
                        workspaceName: duplicate.name,
                        windowID: nil,
                        reason: activeWorkspaceIDs.contains(duplicate.id) ? "still_active" : "protected"
                    )
                )
            }
        }

        if !retiredWorkspaceIDs.isEmpty {
            if domainWorkspaceAuthorityClient == nil {
                await rebuildAndSaveIndexAsync()
                await workspaceDiskWriter.flush(url: workspaceIndexFileURL)
            }
            for window in windowStates?.workspaceWindowHosts ?? [] {
                guard window.workspaceManager.domainWorkspaceAuthorityClient == nil
                    || window.workspaceManager.domainCatalogRefreshRequest == nil
                else { continue }
                window.workspaceManager.reloadWorkspacesFromDisk()
            }
            NotificationCenter.default.post(
                name: .workspaceListDidChange,
                object: nil,
                userInfo: ["managerID": instanceID]
            )
        }

        return WorkspaceDuplicateCleanupResult(
            groupsDetected: groupsDetected,
            groupsConsolidated: groupsConsolidated,
            reassignedWindowIDs: reassignedWindowIDs.sorted(),
            retiredWorkspaceIDs: retiredWorkspaceIDs.sorted { $0.uuidString < $1.uuidString },
            skipped: Self.deduplicatedSkippedItems(skipped),
            backupURL: backupURL
        )
    }

    private func refreshDuplicateCleanupAuthorityProjection() async throws {
        let attempt = beginDomainCatalogAttempt()
        let projection = try await loadDuplicateCleanupAuthorityProjection()
        // A rejected application is not a reconciliation; never classify restores against it.
        if let rejection = applyDuplicateCleanupAuthorityProjection(projection, attempt: attempt).rejection {
            throw DuplicateCleanupCatalogRejected(rejection: rejection)
        }
        let classification = await refreshAuthorityIncompleteRestoreClassification(
            workspaces: workspaces,
            fileURLsByWorkspaceID: domainWorkspaceFileURLsByID,
            revisionsByWorkspaceID: domainWorkspaceRevisionsByID,
            publicationSequence: projection.snapshot.publicationSequence,
            unavailableWorkspaceIDs: projection.snapshot.unavailableWorkspaceIDs
        )
        guard completedAuthorityRestoreClassification(classification) else {
            throw DuplicateCleanupClassificationSuperseded()
        }
    }

    private struct DuplicateCleanupClassificationSuperseded: LocalizedError {
        var errorDescription: String? {
            "Runtime restore classification was superseded before completion."
        }
    }

    /// Reloads the cleanup planner from the same owner that will persist its decisions.
    /// The legacy index is intentionally not updated in authority mode and may omit live records.
    private func loadDuplicateCleanupAuthorityProjection() async throws -> (
        workspaces: [WorkspaceModel],
        snapshot: DomainWorkspaceCatalogSnapshot
    ) {
        guard let domainWorkspaceAuthorityClient else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Runtime workspace authority is unavailable."]
            )
        }
        let snapshot = await domainWorkspaceAuthorityClient.snapshot()
        guard snapshot.isBootstrapped, !snapshot.workspaces.isEmpty else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog is not ready."]
            )
        }
        let workspaces = try snapshot.workspaces.map { try decodeDomainWorkspaceCatalogRecord($0) }
        return (workspaces, snapshot)
    }

    private struct DuplicateCleanupCatalogRejected: LocalizedError {
        let rejection: DomainCatalogRejection
        var errorDescription: String? {
            "Runtime workspace catalog was not accepted (\(rejection))."
        }
    }

    private func applyDuplicateCleanupAuthorityProjection(
        _ projection: (workspaces: [WorkspaceModel], snapshot: DomainWorkspaceCatalogSnapshot),
        attempt: DomainCatalogAttempt
    ) -> DomainCatalogApplicationResult {
        applyDomainWorkspaceCatalog(
            projection.snapshot,
            projection: .full(projection.workspaces),
            preferredActiveWorkspaceID: activeWorkspaceID,
            rootMapPolicy: .decodedModels,
            attempt: attempt
        )
    }

    #if DEBUG
        /// Exercises reconciliation admission only, not the persistence failure that calls it.
        func reconcileDuplicateCleanupAuthorityAfterFailedSaveForTesting() async -> Bool {
            await reconcileDuplicateCleanupAuthorityAfterFailedSave()
        }
    #endif

    /// A domain save can commit its working document before the saved-document phase fails. The
    /// outcome is therefore uncertain: rolling back locally can teach the presentation bridge a
    /// false model for the authoritative digest. Re-project the complete catalog instead. An empty
    /// bootstrapped catalog is valid here and authoritatively removes any local records.
    func reconcileDuplicateCleanupAuthorityAfterFailedSave() async -> Bool {
        guard let domainWorkspaceAuthorityClient else { return false }
        // Until a full reconciliation is accepted, neither metadata nor self-echo may vouch for the
        // optimistic models. An accepted incomplete receipt still counts as reconciliation here.
        setRequiresFullCatalogReconciliation(true)
        for refetchBudget in [1, 0] {
            let attempt = beginDomainCatalogAttempt()
            let snapshot = await domainWorkspaceAuthorityClient.snapshot()
            #if DEBUG
                beforeFailedSaveCatalogApplicationForTesting?(snapshot)
            #endif
            // Closing/cancellation: teardown owns saves; no error and no guessed rollback.
            guard !Task.isCancelled, !isPreparingForWindowClose else { return false }
            guard snapshot.isBootstrapped else {
                reportDomainCatalogFailure(.notBootstrapped, error: NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog is not ready after a failed cleanup save."]
                ), snapshot: snapshot, attempt: attempt)
                return false
            }
            let result: DomainCatalogApplicationResult
            do {
                let projectedWorkspaces = try snapshot.workspaces.map { try decodeDomainWorkspaceCatalogRecord($0) }
                result = applyDuplicateCleanupAuthorityProjection((projectedWorkspaces, snapshot), attempt: attempt)
            } catch {
                // Keep the attempted prepublication until the bridge can provide a valid projection;
                // restoring a guessed fallback is what poisons its self-echo cache.
                reportDomainCatalogFailure(
                    .modelProjection(error.localizedDescription), error: error, snapshot: snapshot, attempt: attempt
                )
                return false
            }
            if result.receipt != nil { return true }
            // A newer accepted full already replaced the optimistic state, or teardown owns saves:
            // never roll back to a guessed fallback. Otherwise a stale floor gets one bounded refetch.
            guard let reason = result.rejection,
                  [.stalePublication, .staleCatalogRevision, .reentrant, .superseded].contains(reason),
                  requiresFullCatalogReconciliation
            else { return false }
            if refetchBudget == 0 {
                reportDomainCatalogFailure(.catalogChangedDuringRefresh, error: NSError(
                    domain: "WorkspaceDuplicateCleanup",
                    code: 8,
                    userInfo: [NSLocalizedDescriptionKey: "Runtime workspace catalog changed during failed-save reconciliation."]
                ), snapshot: snapshot, attempt: attempt)
            }
        }
        return false
    }

    private static func duplicateWindowSnapshots(from windowStates: (any WorkspaceWindowRegistry)?) -> [WorkspaceDuplicateWindowSnapshot] {
        (windowStates?.workspaceWindowHosts ?? []).compactMap { window in
            guard let workspaceID = window.workspaceManager.activeWorkspace?.id else { return nil }
            return WorkspaceDuplicateWindowSnapshot(
                windowID: window.windowID,
                workspaceID: workspaceID,
                hasActiveWork: window.hasActiveWorkPreventingDuplicateCleanup(),
                isFocused: window.isCurrentlyFocused
            )
        }
    }

    private nonisolated static func duplicateWorkspaceGroupPlans(
        workspaces: [WorkspaceModel],
        windowSnapshots: [WorkspaceDuplicateWindowSnapshot],
        excludingWorkspaceIDs: Set<UUID> = []
    ) -> [WorkspaceDuplicateGroupPlan] {
        let eligible = workspaces.filter { workspace in
            let key = WorkspaceRootSetKey(paths: workspace.repoPaths)
            return !workspace.isSystemWorkspace
                && !workspace.isEphemeral
                && workspace.consolidatedIntoWorkspaceID == nil
                && !excludingWorkspaceIDs.contains(workspace.id)
                && !key.isEmpty
        }
        let grouped = Dictionary(grouping: eligible) { workspace in
            WorkspaceRootSetKey(paths: workspace.repoPaths)
        }

        return grouped.compactMap { key, groupWorkspaces -> WorkspaceDuplicateGroupPlan? in
            guard groupWorkspaces.count > 1,
                  let canonical = cleanupCanonicalWorkspace(
                      in: groupWorkspaces,
                      windowSnapshots: windowSnapshots
                  ) else { return nil }
            let sortedWorkspaces = groupWorkspaces.sorted(by: cleanupWorkspaceSort)
            let duplicates = sortedWorkspaces.filter { $0.id != canonical.id }
            // Defensive: workspace IDs inside a duplicate group should be
            // unique, but use a duplicate-tolerant (last-wins) init so the
            // cleanup planner cannot SIGTRAP during recovery.
            let windowIDsByWorkspaceID = Dictionary(
                sortedWorkspaces.map { workspace -> (UUID, [Int]) in
                    let windowIDs = windowSnapshots
                        .filter { $0.workspaceID == workspace.id }
                        .map(\.windowID)
                        .sorted()
                    return (workspace.id, windowIDs)
                },
                uniquingKeysWith: { _, last in last }
            )
            let summary = WorkspaceDuplicateGroupSummary(
                id: key.normalizedPaths.joined(separator: " | "),
                normalizedRepoPaths: key.normalizedPaths,
                canonicalWorkspaceID: canonical.id,
                canonicalWorkspaceName: canonical.name,
                duplicateWorkspaceIDs: duplicates.map(\.id),
                duplicateWorkspaceNames: duplicates.map(\.name),
                windowIDsByWorkspaceID: windowIDsByWorkspaceID
            )
            return WorkspaceDuplicateGroupPlan(
                normalizedRepoPaths: key.normalizedPaths,
                workspaces: sortedWorkspaces,
                canonical: canonical,
                duplicates: duplicates,
                summary: summary
            )
        }
        .sorted { lhs, rhs in
            cleanupWorkspaceSort(lhs.canonical, rhs.canonical)
        }
    }

    private nonisolated static func cleanupCanonicalWorkspace(
        in workspaces: [WorkspaceModel],
        windowSnapshots: [WorkspaceDuplicateWindowSnapshot]
    ) -> WorkspaceModel? {
        guard !workspaces.isEmpty else { return nil }
        let snapshotsByWorkspaceID = Dictionary(grouping: windowSnapshots) { $0.workspaceID }

        func activeWork(_ workspace: WorkspaceModel) -> Bool {
            snapshotsByWorkspaceID[workspace.id]?.contains { $0.hasActiveWork } == true
        }

        func focused(_ workspace: WorkspaceModel) -> Bool {
            snapshotsByWorkspaceID[workspace.id]?.contains { $0.isFocused } == true
        }

        func lowestWindowID(_ workspace: WorkspaceModel) -> Int? {
            snapshotsByWorkspaceID[workspace.id]?.map(\.windowID).min()
        }

        return workspaces.sorted { lhs, rhs in
            let lhsActiveWork = activeWork(lhs)
            let rhsActiveWork = activeWork(rhs)
            if lhsActiveWork != rhsActiveWork {
                return lhsActiveWork
            }

            let lhsFocused = focused(lhs)
            let rhsFocused = focused(rhs)
            if lhsFocused != rhsFocused {
                return lhsFocused
            }

            switch (lowestWindowID(lhs), lowestWindowID(rhs)) {
            case let (.some(lhsWindowID), .some(rhsWindowID)) where lhsWindowID != rhsWindowID:
                return lhsWindowID < rhsWindowID
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                break
            }

            let lhsVisible = !lhs.isHiddenInMenus
            let rhsVisible = !rhs.isHiddenInMenus
            if lhsVisible != rhsVisible {
                return lhsVisible
            }
            if lhs.lastUsed != rhs.lastUsed {
                return lhs.lastUsed > rhs.lastUsed
            }
            if lhs.dateModified != rhs.dateModified {
                return lhs.dateModified > rhs.dateModified
            }
            return cleanupWorkspaceSort(lhs, rhs)
        }.first
    }

    private nonisolated static func cleanupWorkspaceSort(_ lhs: WorkspaceModel, _ rhs: WorkspaceModel) -> Bool {
        let nameComparison = lhs.name.localizedStandardCompare(rhs.name)
        if nameComparison != .orderedSame {
            return nameComparison == .orderedAscending
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private nonisolated static func duplicateDeletionDecision(
        duplicateWorkspaceIDs: Set<UUID>,
        protectedWorkspaceIDs: Set<UUID>,
        activeWorkspaceIDs: Set<UUID>
    ) -> WorkspaceDuplicateDeletionDecision {
        let skipped = duplicateWorkspaceIDs.intersection(protectedWorkspaceIDs.union(activeWorkspaceIDs))
        return WorkspaceDuplicateDeletionDecision(
            deletableWorkspaceIDs: duplicateWorkspaceIDs.subtracting(skipped),
            skippedWorkspaceIDs: skipped
        )
    }

    nonisolated static func mergedCanonicalWorkspace(
        canonical: WorkspaceModel,
        duplicates: [WorkspaceModel],
        now: Date = Date()
    ) -> WorkspaceModel {
        var merged = canonical
        let allWorkspaces = [canonical] + duplicates

        merged.isSystemWorkspace = false
        merged.isHiddenInMenus = canonical.isHiddenInMenus && duplicates.allSatisfy(\.isHiddenInMenus)
        merged.lastUsed = allWorkspaces.map(\.lastUsed).max() ?? canonical.lastUsed
        merged.dateModified = now

        var presetIDs = Set(merged.presets.map(\.id))
        for duplicate in duplicates {
            for preset in duplicate.presets where presetIDs.insert(preset.id).inserted {
                merged.presets.append(preset)
            }
        }
        if merged.activePresetID == nil {
            merged.activePresetID = duplicates.lazy.compactMap(\.activePresetID).first
        }

        if merged.color == nil {
            merged.color = duplicates.lazy.compactMap(\.color).first
        }

        var composeTabIDs = Set(merged.composeTabs.map(\.id))
        for duplicate in duplicates {
            for tab in duplicate.composeTabs where composeTabIDs.insert(tab.id).inserted {
                merged.composeTabs.append(tab)
            }
        }
        if merged.activeComposeTabID == nil {
            merged.activeComposeTabID = duplicates.lazy.compactMap(\.activeComposeTabID).first
        }

        var stashedTabIDs = Set(merged.stashedTabs.map(\.id))
        for duplicate in duplicates {
            for stashedTab in duplicate.stashedTabs where stashedTabIDs.insert(stashedTab.id).inserted {
                merged.stashedTabs.append(stashedTab)
            }
        }
        merged.normalizeComposeTabInvariants()

        merged.selectedMetaPromptIDs = Array(Set(allWorkspaces.flatMap(\.selectedMetaPromptIDs)))
            .sorted { $0.uuidString < $1.uuidString }

        if merged.copyPresetId == nil {
            merged.copyPresetId = duplicates.lazy.compactMap(\.copyPresetId).first
        }
        if merged.copyCustomizations == nil {
            merged.copyCustomizations = duplicates.lazy.compactMap(\.copyCustomizations).first
        }
        if merged.chatPresetId == nil {
            merged.chatPresetId = duplicates.lazy.compactMap(\.chatPresetId).first
        }

        return merged
    }

    private nonisolated static func writeDuplicateCleanupBackup(
        for plans: [WorkspaceDuplicateGroupPlan],
        directoryURL: URL? = nil
    ) throws -> URL {
        let backup = WorkspaceDuplicateCleanupBackup(
            createdAt: Date(),
            groups: plans.map { plan in
                WorkspaceDuplicateCleanupBackup.BackupGroup(
                    canonicalBeforeMerge: plan.canonical,
                    duplicatesBeforeDelete: plan.duplicates
                )
            }
        )

        let directory: URL
        if let directoryURL {
            try AppProfileLocations.current.validateMetadataFile(directoryURL)
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            directory = directoryURL
        } else {
            directory = try duplicateCleanupBackupDirectoryURL()
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let fileURL = directory.appendingPathComponent(
            "workspace-dedup-\(formatter.string(from: backup.createdAt))-\(UUID().uuidString).json"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try WorkspaceFileWrite.atomicallyWithoutOverwriting(
            encoder.encode(backup),
            to: fileURL
        )
        return fileURL
    }

    private nonisolated static func duplicateCleanupBackupDirectoryURL() throws -> URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Application Support directory is unavailable."]
            )
        }
        let directory = appSupport
            .appendingPathComponent(MCPFilesystemIdentity.current.applicationStateDirectoryName, isDirectory: true)
            .appendingPathComponent("workspace-cleanup-backups", isDirectory: true)
        try AppProfileLocations.current.validateMetadataFile(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func preserveDuplicateWorkspaceStorage(_ workspace: WorkspaceModel) async {
        // Phase 2 removes duplicate records from the index, but intentionally keeps
        // the backing workspace directory/file in place. Rehomed session sidecars are copies;
        // retaining the originals keeps retirement recoverable without a destructive move.
        await workspaceDiskWriter.flush(url: workspaceFileURL(for: workspace))
    }

    /// Retires one duplicate through the authoritative document path without deleting its storage.
    /// The caller removes the local projection only after this awaited save succeeds.
    func persistDuplicateWorkspaceRetirement(
        _ duplicate: WorkspaceModel,
        into canonicalWorkspaceID: UUID
    ) async throws {
        guard let duplicateIndex = workspaceIndex(for: duplicate.id) else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Duplicate workspace disappeared before retirement."]
            )
        }
        let duplicateBeforeRetirement = workspaces[duplicateIndex]
        guard duplicateBeforeRetirement == duplicate,
              duplicateBeforeRetirement.consolidatedIntoWorkspaceID == nil,
              !duplicateBeforeRetirement.isSystemWorkspace,
              !duplicateBeforeRetirement.isEphemeral,
              let canonical = workspace(withID: canonicalWorkspaceID),
              WorkspaceRootSetKey(paths: duplicateBeforeRetirement.repoPaths)
              == WorkspaceRootSetKey(paths: canonical.repoPaths)
        else {
            throw NSError(
                domain: "WorkspaceDuplicateCleanup",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Duplicate workspace changed before retirement."]
            )
        }
        var retired = duplicateBeforeRetirement
        retired.isHiddenInMenus = true
        retired.consolidatedIntoWorkspaceID = canonicalWorkspaceID
        retired.dateModified = Date()
        // Keep the local projection identical to the outbound document while the authority call is
        // awaited; the presentation bridge uses it to suppress the exact self-echo.
        workspaces[duplicateIndex] = retired
        do {
            let retiredURL = try await saveWorkspaceToFileAsync(
                retired,
                preserveDiskRepoPathsIfUnchangedSinceBaseline: false,
                source: .duplicateCleanupRetireDuplicate
            )
            await workspaceDiskWriter.flush(url: retiredURL)
        } catch {
            if domainWorkspaceAuthorityClient != nil {
                _ = await reconcileDuplicateCleanupAuthorityAfterFailedSave()
            } else if let rollbackIndex = workspaceIndex(for: duplicate.id),
                      workspaces[rollbackIndex] == retired
            {
                workspaces[rollbackIndex] = duplicateBeforeRetirement
            }
            throw error
        }
    }

    nonisolated static func test_duplicateWorkspaceGroups(
        workspaces: [WorkspaceModel],
        activeWindows: [(windowID: Int, workspaceID: UUID, hasActiveWork: Bool, isFocused: Bool)] = []
    ) -> [WorkspaceDuplicateGroupSummary] {
        let snapshots = activeWindows.map {
            WorkspaceDuplicateWindowSnapshot(
                windowID: $0.windowID,
                workspaceID: $0.workspaceID,
                hasActiveWork: $0.hasActiveWork,
                isFocused: $0.isFocused
            )
        }
        return duplicateWorkspaceGroupPlans(workspaces: workspaces, windowSnapshots: snapshots).map(\.summary)
    }

    nonisolated static func test_duplicateDeletionDecision(
        duplicateWorkspaceIDs: Set<UUID>,
        protectedWorkspaceIDs: Set<UUID>,
        activeWorkspaceIDs: Set<UUID>
    ) -> (deletableWorkspaceIDs: Set<UUID>, skippedWorkspaceIDs: Set<UUID>) {
        let decision = duplicateDeletionDecision(
            duplicateWorkspaceIDs: duplicateWorkspaceIDs,
            protectedWorkspaceIDs: protectedWorkspaceIDs,
            activeWorkspaceIDs: activeWorkspaceIDs
        )
        return (decision.deletableWorkspaceIDs, decision.skippedWorkspaceIDs)
    }

    private nonisolated static func deduplicatedSkippedItems(
        _ items: [WorkspaceDuplicateCleanupSkippedItem]
    ) -> [WorkspaceDuplicateCleanupSkippedItem] {
        var seen = Set<String>()
        return items.filter { item in
            let key = [
                item.workspaceID.uuidString,
                item.windowID.map(String.init) ?? "nil",
                item.reason
            ].joined(separator: "|")
            return seen.insert(key).inserted
        }
    }

    private nonisolated static func duplicateCleanupPersistenceFailureReason(
        _ error: Error
    ) -> String {
        let prefix = (error as? DomainWorkspaceAuthorityOperationError)?.workingCommitted == true
            ? "persist_incomplete_working_committed"
            : "persist_failed"
        return "\(prefix): \(error.localizedDescription)"
    }
}
