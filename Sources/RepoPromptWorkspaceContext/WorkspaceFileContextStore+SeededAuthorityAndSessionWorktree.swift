import CoreServices
import Dispatch
import Foundation
import RepoPromptCodeMapCore
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore
#if DEBUG
    import CryptoKit
#endif

extension WorkspaceFileContextStore {
    func schedulePublishedSeededAuthorityReconciliationIfPossible(rootID: UUID) {
        guard publishedSeededAuthorityStatesByRootID[rootID]?.activeMutationDepth == 0,
              seededAuthorityReconciliationTasksByRootID[rootID] == nil,
              seededAuthorityPendingGenerationByRootID[rootID] != nil
        else { return }
        seededAuthorityReconciliationTasksByRootID[rootID] = Task { [weak self] in
            await self?.reconcilePublishedSeededAuthority(rootID: rootID)
        }
    }

    func reconcilePublishedSeededAuthority(rootID: UUID) async {
        while let capturedGeneration = seededAuthorityPendingGenerationByRootID[rootID],
              let fence = publishedSeededAuthorityFencesByRootID[rootID],
              let authorityClaim = publishedSeededAuthorityClaimsByRootID[rootID],
              let state = rootStatesByID[rootID]
        {
            guard publishedSeededAuthorityStatesByRootID[rootID]?.activeMutationDepth == 0 else { break }
            seededAuthorityPendingGenerationByRootID.removeValue(forKey: rootID)
            publishedSeededAuthorityStatesByRootID[rootID]?.isReconciling = true
            do {
                let replacement = try await authorityClaim
                    .recapturePublishedAuthorityFence(replacing: fence)
                guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: state.lifetimeID),
                      publishedSeededAuthorityFencesByRootID[rootID] == fence,
                      publishedSeededAuthorityStatesByRootID[rootID]?.activeMutationDepth == 0,
                      seededAuthorityPendingGenerationByRootID[rootID].map({ $0 > capturedGeneration }) != true,
                      await workspaceStateAuthority.pendingInitializationAuthorityFenceIsCurrent(replacement),
                      workspaceStateAuthority
                      .pendingInitializationAuthorityFenceIsSynchronouslyCurrent(replacement)
                else {
                    continue
                }

                if replacement.snapshot != fence.snapshot {
                    guard await reconcilePublishedSeededAuthorityChange(
                        rootID: rootID,
                        state: state,
                        base: fence,
                        replacement: replacement,
                        capturedGeneration: capturedGeneration
                    ) else {
                        failPublishedSeededAuthorityReconciliation(rootID: rootID, state: state)
                        break
                    }
                    guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: state.lifetimeID),
                          publishedSeededAuthorityStatesByRootID[rootID]?.activeMutationDepth == 0,
                          seededAuthorityPendingGenerationByRootID[rootID].map({ $0 > capturedGeneration }) != true,
                          await workspaceStateAuthority.pendingInitializationAuthorityFenceIsCurrent(replacement),
                          workspaceStateAuthority
                          .pendingInitializationAuthorityFenceIsSynchronouslyCurrent(replacement)
                    else {
                        continue
                    }
                }
                publishedSeededAuthorityFencesByRootID[rootID] = replacement
                markPublishedSeededAuthorityCurrent(rootID: rootID)
            } catch {
                if await workspaceStateAuthority.collectionMutationFenceReason(
                    for: fence.repositoryKey
                ) != nil {
                    seededAuthorityPendingGenerationByRootID[rootID] = max(
                        seededAuthorityPendingGenerationByRootID[rootID] ?? 0,
                        capturedGeneration
                    )
                    publishedSeededAuthorityStatesByRootID[rootID]?.isBlocked = true
                    break
                }
                guard publishedSeededAuthorityStatesByRootID[rootID]?.activeMutationDepth == 0 else { break }
                if publishedSeededAuthorityStatesByRootID[rootID]?.fullCrawlAttemptedGeneration == nil,
                   isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: state.lifetimeID)
                {
                    publishedSeededAuthorityStatesByRootID[rootID]?.fullCrawlAttemptedGeneration = capturedGeneration
                    #if DEBUG
                        publishedSeededAuthorityFullCrawlCountsByRootID[rootID, default: 0] += 1
                    #endif
                    if await state.service.reconcileEntireTreeForAuthorityChange() {
                        publishedSeededAuthorityStatesByRootID[rootID]?.fullCrawlCompletedGeneration = capturedGeneration
                    }
                    await waitForCurrentPublisherIngress(rootIDs: [rootID])
                }
                if await retirePublishedSeededAuthorityAfterUnifiedFullCrawl(rootID: rootID, state: state) {
                    break
                }
                failPublishedSeededAuthorityReconciliation(rootID: rootID, state: state)
                break
            }
            guard seededAuthorityPendingGenerationByRootID[rootID].map({ $0 > capturedGeneration }) == true else {
                break
            }
        }
        seededAuthorityReconciliationTasksByRootID.removeValue(forKey: rootID)
        publishedSeededAuthorityStatesByRootID[rootID]?.isReconciling = false
        schedulePublishedSeededAuthorityReconciliationIfPossible(rootID: rootID)
    }

    func markPublishedSeededAuthorityCurrent(rootID: UUID) {
        guard var authority = publishedSeededAuthorityStatesByRootID[rootID] else { return }
        authority.pendingInvalidationGeneration = nil
        authority.isBlocked = false
        authority.isReconciling = false
        authority.reconciliationFailed = false
        authority.fullCrawlAttemptedGeneration = nil
        authority.fullCrawlCompletedGeneration = nil
        publishedSeededAuthorityStatesByRootID[rootID] = authority
        resumePublishedSeededAuthorityWaiters(rootID: rootID, error: nil)
    }

    enum PublishedSeededAuthorityReconcilePlan {
        case adoptWithoutScan
        case targetedFolders(folders: Set<String>, modifiedFiles: Set<String>)
        case fullCrawl
    }

    func reconcilePublishedSeededAuthorityChange(
        rootID: UUID,
        state: RootState,
        base: GitWorkspacePendingInitializationAuthorityFence,
        replacement: GitWorkspacePendingInitializationAuthorityFence,
        capturedGeneration: UInt64
    ) async -> Bool {
        let plan = await publishedSeededAuthorityReconcilePlan(
            base: base,
            replacement: replacement
        )
        switch plan {
        case .adoptWithoutScan:
            return true
        case let .targetedFolders(folders, modifiedFiles):
            guard await state.service.reconcileFoldersForAuthorityChange(
                folders: folders,
                modifiedFiles: modifiedFiles
            ) else {
                return await reconcileEntireTreeForPublishedAuthorityChange(
                    rootID: rootID,
                    state: state,
                    capturedGeneration: capturedGeneration
                )
            }
            await waitForCurrentPublisherIngress(rootIDs: [rootID])
            return true
        case .fullCrawl:
            return await reconcileEntireTreeForPublishedAuthorityChange(
                rootID: rootID,
                state: state,
                capturedGeneration: capturedGeneration
            )
        }
    }

    func reconcileEntireTreeForPublishedAuthorityChange(
        rootID: UUID,
        state: RootState,
        capturedGeneration: UInt64
    ) async -> Bool {
        guard publishedSeededAuthorityStatesByRootID[rootID]?.fullCrawlAttemptedGeneration == nil else {
            return false
        }
        publishedSeededAuthorityStatesByRootID[rootID]?.fullCrawlAttemptedGeneration = capturedGeneration
        #if DEBUG
            publishedSeededAuthorityFullCrawlCountsByRootID[rootID, default: 0] += 1
        #endif
        do {
            try await state.service.refreshIgnoreRules()
        } catch { return false }
        guard await state.service.reconcileEntireTreeForAuthorityChange() else { return false }
        publishedSeededAuthorityStatesByRootID[rootID]?.fullCrawlCompletedGeneration = capturedGeneration
        await waitForCurrentPublisherIngress(rootIDs: [rootID])
        return true
    }

    func publishedSeededAuthorityReconcilePlan(
        base: GitWorkspacePendingInitializationAuthorityFence,
        replacement: GitWorkspacePendingInitializationAuthorityFence
    ) async -> PublishedSeededAuthorityReconcilePlan {
        let baseSnapshot = base.snapshot
        let replacementSnapshot = replacement.snapshot
        guard publishedSeededAuthoritySnapshotsShareTargetedReconcileEnvelope(baseSnapshot, replacementSnapshot),
              base.targetLayout == replacement.targetLayout,
              base.repositoryRelativeRootPrefix == replacement.repositoryRelativeRootPrefix
        else {
            return .fullCrawl
        }
        guard baseSnapshot.treeOID != replacementSnapshot.treeOID else {
            // Tree-identical authority churn (for example index-only invalidation) does not
            // require filesystem reconciliation. Any same-tree working-tree writes must still
            // arrive through the live watcher, matching ordinary edit freshness semantics.
            return .adoptWithoutScan
        }
        do {
            let deltas = try await worktreeSeedGitService.diffTrees(
                baseTreeOID: baseSnapshot.treeOID,
                targetTreeOID: replacementSnapshot.treeOID,
                in: replacement.targetLayout,
                prefix: replacement.repositoryRelativeRootPrefix,
                limits: .delta,
                priority: .rootBootstrap
            )
            guard let target = targetedAuthorityReconcileTarget(
                from: deltas,
                prefix: replacement.repositoryRelativeRootPrefix
            ) else {
                return .fullCrawl
            }
            return target.folders.isEmpty && target.modifiedFiles.isEmpty
                ? .adoptWithoutScan
                : .targetedFolders(folders: target.folders, modifiedFiles: target.modifiedFiles)
        } catch {
            return .fullCrawl
        }
    }

    func publishedSeededAuthoritySnapshotsShareTargetedReconcileEnvelope(
        _ base: GitWorkspaceAuthoritySnapshot,
        _ target: GitWorkspaceAuthoritySnapshot
    ) -> Bool {
        base.repositoryKey == target.repositoryKey
            && base.repositoryNamespace == target.repositoryNamespace
            && base.objectFormat == target.objectFormat
            && base.repositoryRelativeRootPrefix == target.repositoryRelativeRootPrefix
            && base.repositoryBindingEpoch == target.repositoryBindingEpoch
            && base.layoutGeneration == target.layoutGeneration
            && base.checkoutConfigurationGeneration == target.checkoutConfigurationGeneration
            && base.policyIdentity == target.policyIdentity
    }

    func targetedAuthorityReconcileTarget(
        from deltas: [GitTreeDeltaRecord],
        prefix: GitRepositoryRelativeRootPrefix
    ) -> (folders: Set<String>, modifiedFiles: Set<String>)? {
        var folders = Set<String>()
        var modifiedFiles = Set<String>()
        for delta in deltas {
            if delta.oldMode == "160000" || delta.newMode == "160000" {
                return nil
            }
            switch delta.status {
            case .added, .deleted, .renamed, .copied:
                break
            case .modified:
                guard let rootRelativePath = rootRelativePath(
                    delta.repositoryRelativePath,
                    prefix: prefix
                ) else { return nil }
                if targetedAuthorityReconcileRequiresFullCrawl(rootRelativePath) {
                    return nil
                }
                modifiedFiles.insert(rootRelativePath)
            case .typeChanged, .unmerged:
                return nil
            }
            guard collectTargetedAuthorityReconcileFolder(
                repositoryRelativePath: delta.repositoryRelativePath,
                prefix: prefix,
                into: &folders
            ) else {
                return nil
            }
            if let source = delta.sourceRepositoryRelativePath {
                guard collectTargetedAuthorityReconcileFolder(
                    repositoryRelativePath: source,
                    prefix: prefix,
                    into: &folders
                ) else {
                    return nil
                }
            }
        }
        return (folders, modifiedFiles)
    }

    func collectTargetedAuthorityReconcileFolder(
        repositoryRelativePath: String,
        prefix: GitRepositoryRelativeRootPrefix,
        into folders: inout Set<String>
    ) -> Bool {
        guard let rootRelativePath = rootRelativePath(
            repositoryRelativePath,
            prefix: prefix
        ) else {
            return false
        }
        if rootRelativePath.isEmpty {
            folders.insert("")
            return true
        }
        if targetedAuthorityReconcileRequiresFullCrawl(rootRelativePath) {
            return false
        }
        collectAuthorityReconcileAncestorFolders(for: rootRelativePath, into: &folders)
        return true
    }

    func collectAuthorityReconcileAncestorFolders(
        for rootRelativePath: String,
        into folders: inout Set<String>
    ) {
        var folder = authorityReconcileParentDirectory(of: rootRelativePath)
        while true {
            folders.insert(folder)
            guard !folder.isEmpty else { return }
            folder = authorityReconcileParentDirectory(of: folder)
        }
    }

    func authorityReconcileParentDirectory(of relativePath: String) -> String {
        let parent = (relativePath as NSString).deletingLastPathComponent
        return parent == "." ? "" : parent
    }

    func rootRelativePath(
        _ repositoryRelativePath: String,
        prefix: GitRepositoryRelativeRootPrefix
    ) -> String? {
        let prefixValue = prefix.value
        guard !prefixValue.isEmpty else { return repositoryRelativePath }
        guard repositoryRelativePath == prefixValue || repositoryRelativePath.hasPrefix(prefixValue + "/") else {
            return nil
        }
        if repositoryRelativePath == prefixValue { return "" }
        return String(repositoryRelativePath.dropFirst(prefixValue.count + 1))
    }

    func targetedAuthorityReconcileRequiresFullCrawl(_ rootRelativePath: String) -> Bool {
        let components = rootRelativePath.split(separator: "/")
        return components.contains { component in
            component == ".gitignore"
                || component == ".gitattributes"
                || component == ".worktreeinclude"
                || component == ".repo_ignore"
                || component == ".cursorignore"
        }
    }

    func retirePublishedSeededAuthorityAfterUnifiedFullCrawl(
        rootID: UUID,
        state: RootState
    ) async -> Bool {
        guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: state.lifetimeID),
              let authority = publishedSeededAuthorityStatesByRootID[rootID],
              authority.activeMutationDepth == 0,
              authority.fullCrawlCompletedGeneration != nil
        else { return false }

        // The seeded authority retires after a successful full crawl. Transfer ongoing
        // exclude observation to the ordinary loaded-root owner before releasing its token.
        do {
            try await observeRepositoryExcludes(rootID: rootID)
        } catch { return false }
        guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: state.lifetimeID),
              publishedSeededAuthorityStatesByRootID[rootID]?.epoch == authority.epoch,
              publishedSeededAuthorityStatesByRootID[rootID]?.activeMutationDepth == 0
        else { return false }
        seededAuthorityPendingGenerationByRootID.removeValue(forKey: rootID)
        let claim = publishedSeededAuthorityClaimsByRootID.removeValue(forKey: rootID)
        let fence = publishedSeededAuthorityFencesByRootID.removeValue(forKey: rootID)
        publishedSeededAuthorityStatesByRootID.removeValue(forKey: rootID)
        resumePublishedSeededAuthorityWaiters(rootID: rootID, error: nil)
        if let claim {
            await claim.release()
        } else if let fence {
            await workspaceStateAuthority.releasePendingInitializationAuthorityFence(fence)
        }
        return true
    }

    func failPublishedSeededAuthorityReconciliation(rootID: UUID, state: RootState) {
        guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: state.lifetimeID),
              var authority = publishedSeededAuthorityStatesByRootID[rootID]
        else { return }
        authority.isBlocked = true
        authority.isReconciling = false
        authority.reconciliationFailed = true
        publishedSeededAuthorityStatesByRootID[rootID] = authority
        resumePublishedSeededAuthorityWaiters(
            rootID: rootID,
            error: WorkspaceSessionWorktreeOwnershipError.unavailableRoot(state.root.standardizedFullPath)
        )
    }

    #if DEBUG
        enum PrimaryRootQueryabilityFailureForTesting { case blocked, failed }

        /// Fail-closed fault injection at the shared authority predicate, never a readiness override.
        func setPrimaryRootQueryabilityFailureForTesting(rootID: UUID, failure: PrimaryRootQueryabilityFailureForTesting?) {
            primaryRootQueryabilityFailuresForTesting[rootID] = failure
        }
    #endif

    func publishedSeededAuthorityIsQueryable(rootID: UUID) -> Bool {
        if repositoryExcludeObservations[rootID]?.isBlocked == true { return false }
        #if DEBUG
            if primaryRootQueryabilityFailuresForTesting[rootID] != nil { return false }
        #endif
        guard let fence = publishedSeededAuthorityFencesByRootID[rootID] else { return true }
        guard let state = publishedSeededAuthorityStatesByRootID[rootID],
              !state.isBlocked,
              !state.reconciliationFailed
        else { return false }
        return workspaceStateAuthority.pendingInitializationAuthorityFenceIsSynchronouslyCurrent(fence)
    }

    /// An edit's original-file read passes its pre-write deadline: the Git-sync wait then gives up
    /// at that deadline instead of parking indefinitely. Expiry only removes this waiter through
    /// the cancellation path; the root stays blocked and reconciliation keeps its schedule.
    func requirePublishedSeededAuthorityFresh(
        rootID: UUID,
        editDeadline: MCPDomainAdmissionDeadline?,
        phase: String
    ) async throws {
        let call = MCPDomainMutationCall.current
        var span: MCPDomainMutationCall.Span?
        func finish(_ outcome: MCPDomainMutationCall.Outcome) {
            if let call, let span { call.end(span, outcome) }
        }
        do {
            if let editDeadline {
                try Task.checkCancellation()
                try editDeadline.check()
            }
            guard editDeadline != nil || call != nil,
                  publishedSeededAuthorityFencesByRootID[rootID] != nil,
                  !publishedSeededAuthorityIsQueryable(rootID: rootID)
            else {
                try await requirePublishedSeededAuthorityFresh(rootID: rootID)
                return
            }
            span = call?.begin(.gitSyncWait, detail: phase)
            if let editDeadline {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await self.requirePublishedSeededAuthorityFresh(rootID: rootID) }
                    group.addTask { try await editDeadline.waitUntilExpired() }
                    try await group.next()
                    group.cancelAll()
                    try editDeadline.check()
                }
            } else {
                try await requirePublishedSeededAuthorityFresh(rootID: rootID)
            }
            finish(.completed)
        } catch is MCPDomainAdmissionDeadline.Expired {
            finish(.expired)
            throw WorkspaceSeededAuthorityWaitTimeout()
        } catch is CancellationError {
            finish(.cancelled)
            throw CancellationError()
        } catch {
            finish(.failed)
            throw error
        }
    }

    func requirePublishedSeededAuthorityFresh(rootID: UUID) async throws {
        if repositoryExcludeObservations[rootID]?.isBlocked == true {
            let path = rootStatesByID[rootID]?.root.standardizedFullPath ?? rootID.uuidString
            throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(path)
        }
        while publishedSeededAuthorityFencesByRootID[rootID] != nil {
            if publishedSeededAuthorityIsQueryable(rootID: rootID) { return }
            guard let state = publishedSeededAuthorityStatesByRootID[rootID],
                  !state.reconciliationFailed,
                  state.isBlocked
            else {
                let path = rootStatesByID[rootID]?.root.standardizedFullPath ?? rootID.uuidString
                throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(path)
            }
            let waiterID = UUID()
            let _: Void = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    publishedSeededAuthorityWaitersByRootID[rootID, default: [:]][waiterID] = continuation
                }
            } onCancel: {
                Task { await self.cancelPublishedSeededAuthorityWaiter(rootID: rootID, waiterID: waiterID) }
            }
        }
    }

    func cancelPublishedSeededAuthorityWaiter(rootID: UUID, waiterID: UUID) {
        guard let continuation = publishedSeededAuthorityWaitersByRootID[rootID]?
            .removeValue(forKey: waiterID)
        else { return }
        if publishedSeededAuthorityWaitersByRootID[rootID]?.isEmpty == true {
            publishedSeededAuthorityWaitersByRootID.removeValue(forKey: rootID)
        }
        continuation.resume(throwing: CancellationError())
    }

    func resumePublishedSeededAuthorityWaiters(rootID: UUID, error: Error?) {
        let waiters = publishedSeededAuthorityWaitersByRootID.removeValue(forKey: rootID) ?? [:]
        for continuation in waiters.values {
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    func fallBackPendingSeededRoot(
        _ pendingID: WorkspacePendingSeededRootID,
        reason: WorkspaceRootSeedFallbackReason,
        startupContext: WorktreeStartupContext
    ) async {
        guard var pending = pendingSeededRootsByID[pendingID] else { return }
        if case .fallingBack = pending.phase { return }
        pending.phase = .fallingBack(reason)
        pending.terminalFallbackReason = pending.terminalFallbackReason ?? reason
        pendingSeededRootsByID[pendingID] = pending
        WorkspaceContextStartupInstrumentation.record(
            .seedFallback,
            context: startupContext,
            route: .diffSeedServing,
            fallback: reason
        )
        WorkspaceContextStartupInstrumentation.recordSeedFullCrawlFallback()
        await discardPendingSeededRoot(pendingID, terminalPhase: .aborted)
    }

    func abortPendingSeededRoots(_ pendingIDs: [WorkspacePendingSeededRootID]) async {
        for pendingID in pendingIDs {
            await discardPendingSeededRoot(pendingID, terminalPhase: .aborted)
        }
    }

    func discardPendingSeededRoot(
        _ pendingID: WorkspacePendingSeededRootID,
        terminalPhase: WorkspacePendingSeededRootPhase
    ) async {
        guard var pending = pendingSeededRootsByID[pendingID] else { return }
        pending.phase = terminalPhase
        pendingSeededRootsByID[pendingID] = pending
        pending.state.service.fseventRecoverySignal.clear()
        await pending.state.service.abortSeededPreparation(initializationID: pending.initializationID)
        pending.attachment?.cancel()
        if let subscription = pending.attachment?.subscription {
            publisherIngressCoordinator.closePublisherIngress(subscription)
            await publisherIngressCoordinator.waitForCurrentPublisherIngress(rootIDs: [pending.state.root.id])
        }
        if let authorityClaim = pending.authorityClaim {
            await authorityClaim.release()
        } else if let fence = pending.authorityFence {
            await worktreeSeedGitService.releasePendingInitializationAuthorityFence(fence)
        }
        pendingSeededRootsByID.removeValue(forKey: pendingID)
        if pendingSeededRootIDsByStandardizedPath[pending.standardizedPath] == pendingID {
            pendingSeededRootIDsByStandardizedPath.removeValue(forKey: pending.standardizedPath)
        }
        finishPendingSeededRootVisibility(path: pending.standardizedPath)
        if let record = sessionWorktreeOwnershipRecordsByToken[pending.token] {
            sessionWorktreeOwnershipRecordsByToken[pending.token] = SessionWorktreeOwnershipRecord(
                bindingFingerprint: record.bindingFingerprint,
                roots: record.roots,
                pendingSeededRootIDs: record.pendingSeededRootIDs.filter { $0 != pendingID }
            )
        }
    }

    func prepareSessionWorktreeOwnership(
        ownerID: UUID,
        bindingFingerprint: String,
        physicalRootPaths: [String],
        startupContext: WorktreeStartupContext? = nil,
        initializationHintsByPhysicalRootPath: [String: WorkspaceRootMaterializationHint] = [:]
    ) async throws -> WorkspaceSessionWorktreeOwnershipPreparation {
        #if DEBUG
            var receiptConsumptionDecision = WorkspaceContextStartupInstrumentation.ReceiptConsumptionDecision()
        #endif
        let standardizedPaths = Array(Set(physicalRootPaths.map {
            StandardizedPath.absolute(($0 as NSString).expandingTildeInPath)
        })).sorted()
        // Configuration/ownership conflicts are deterministic admission failures. Reject them
        // before advancing owner generations or reserving provisional roots; never promote an
        // ordinary visible workspace folder into session-owned execution authority.
        for path in standardizedPaths {
            if let configuration = rootLoadConfigurationsByPath[path], configuration.kind != .sessionWorktree {
                throw WorkspaceSessionWorktreeOwnershipError.invalidRootKind(path)
            }
        }
        if let installedToken = installedSessionWorktreeOwnershipTokenByOwnerID[ownerID],
           let installedRecord = sessionWorktreeOwnershipRecordsByToken[installedToken],
           installedRecord.bindingFingerprint == bindingFingerprint,
           installedRecord.roots.map(\.standardizedPhysicalPath).sorted() == standardizedPaths,
           sessionWorktreeOwnershipRecordIsCurrent(
               installedRecord,
               ownedBy: installedToken,
               requireOpenWatcherIngress: false
           )
        {
            if !sessionWorktreeOwnershipRecordIsCurrent(
                installedRecord,
                ownedBy: installedToken,
                requireOpenWatcherIngress: true
            ) {
                // Installed ownership identity is intact; only watcher ingress is temporarily
                // closed (for example during wrapped watcher recovery). Join recovery without
                // advancing owner generation so already-admitted turns keep their authority.
                let observedLatestGeneration = latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID]
                for root in installedRecord.roots {
                    try Task.checkCancellation()
                    guard latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] == observedLatestGeneration,
                          installedSessionWorktreeOwnershipTokenByOwnerID[ownerID] == installedToken
                    else {
                        throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
                    }
                    try await reconcileAggregateWatcherDemand(rootID: root.rootID)
                }
                try Task.checkCancellation()
                guard latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] == observedLatestGeneration,
                      installedSessionWorktreeOwnershipTokenByOwnerID[ownerID] == installedToken,
                      let currentRecord = sessionWorktreeOwnershipRecordsByToken[installedToken],
                      currentRecord.bindingFingerprint == bindingFingerprint,
                      currentRecord.roots == installedRecord.roots,
                      sessionWorktreeOwnershipRecordIsCurrent(
                          currentRecord,
                          ownedBy: installedToken,
                          requireOpenWatcherIngress: true
                      )
                else {
                    throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
                }
            }
            #if DEBUG
                if let startupContext {
                    receiptConsumptionDecision.ownershipReused = true
                    receiptConsumptionDecision.finalObservation = .disabled
                    WorkspaceContextStartupInstrumentation.recordReceiptConsumptionDecision(
                        correlationID: startupContext.correlationID,
                        decision: receiptConsumptionDecision
                    )
                }
            #endif
            return WorkspaceSessionWorktreeOwnershipPreparation(
                token: installedToken,
                bindingFingerprint: bindingFingerprint,
                roots: installedRecord.roots,
                reusesInstalledOwnership: true
            )
        }

        let generation = (latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] ?? 0) &+ 1
        #if DEBUG
            receiptConsumptionDecision.ownershipReused = false
        #endif
        latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] = generation
        let installedToken = installedSessionWorktreeOwnershipTokenByOwnerID[ownerID]
        if let installedToken,
           let installedRecord = sessionWorktreeOwnershipRecordsByToken[installedToken]
        {
            for root in installedRecord.roots {
                invalidateRootSeedSearchShadow(rootID: root.rootID)
            }
        }
        let token = WorkspaceSessionWorktreeOwnershipToken(ownerID: ownerID, generation: generation)
        let supersededTokens = sessionWorktreeOwnershipRecordsByToken.keys.filter {
            $0.ownerID == ownerID && $0 != installedToken
        }
        var supersededResources = SessionWorktreeOwnershipRemoval()
        for supersededToken in supersededTokens {
            supersededResources.append(removeSessionWorktreeOwnershipToken(supersededToken))
        }
        await cleanupOrphanedSessionWorktreeResources(supersededResources)
        guard latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] == generation else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }

        sessionWorktreeOwnershipRecordsByToken[token] = SessionWorktreeOwnershipRecord(
            bindingFingerprint: bindingFingerprint,
            roots: [],
            pendingSeededRootIDs: []
        )
        reserveSessionWorktreePaths(standardizedPaths, for: token)
        do {
            var preparedRoots: [WorkspaceSessionWorktreeOwnedRoot] = []
            var materializationHintObservations: [String: WorkspaceRootMaterializationHintObservation] = [:]
            var rootSeedShadowPreparations: [WorkspaceRootSeedShadowPreparation] = []
            var pendingSeededRootPreparations: [WorkspacePendingSeededRootPreparation] = []
            for path in standardizedPaths {
                try Task.checkCancellation()
                guard latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] == generation else {
                    throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
                }
                let hint = initializationHintsByPhysicalRootPath[path]
                #if DEBUG
                    if let hint, let startupContext {
                        receiptConsumptionDecision.ownerGenerationMatch = hint.expectedOwnerBindingGeneration == generation
                            ? .match
                            : .mismatch
                        receiptConsumptionDecision.hintSessionMatch = hint.agentSessionID == ownerID
                            ? .match
                            : .mismatch
                        receiptConsumptionDecision.hintCorrelationMatch = hint.correlationID == startupContext.correlationID
                            ? .match
                            : .mismatch
                        receiptConsumptionDecision.hintOwnerMatch = startupContext.agentSessionID == ownerID
                            ? .match
                            : .mismatch
                    }
                #endif
                var servingFallbackReason: WorkspaceRootSeedFallbackReason?
                if let startupContext,
                   startupContext.flags.serveDiffSeededWorktreeStartup,
                   startupContext.servingControl == .automatic,
                   let hint
                {
                    let observation: WorkspaceRootMaterializationHintObservation = if hint.expectedOwnerBindingGeneration != generation
                        || hint.agentSessionID != ownerID
                        || startupContext.agentSessionID != ownerID
                    {
                        .fallback(.ownerSuperseded)
                    } else {
                        await rootMaterializationHintEvaluator.observe(
                            hint,
                            observationEnabled: true
                        )
                    }
                    try Task.checkCancellation()
                    guard latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] == generation else {
                        throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
                    }
                    materializationHintObservations[path] = observation
                    #if DEBUG
                        switch observation {
                        case .observationDisabled:
                            receiptConsumptionDecision.initialHintObservation = .disabled
                        case let .fallback(reason):
                            receiptConsumptionDecision.initialHintObservation = .fallback(reason)
                        case .eligible:
                            receiptConsumptionDecision.initialHintObservation = .eligible
                        }
                    #endif
                    switch observation {
                    case .observationDisabled:
                        break
                    case let .fallback(reason):
                        servingFallbackReason = reason
                        WorkspaceContextStartupInstrumentation.record(
                            .seedFallback,
                            context: startupContext,
                            route: .diffSeedServing,
                            fallback: reason
                        )
                    case .eligible:
                        let attempt = try await FileSystemService.withContentReadForegroundActivity(
                            kind: .rootLoad
                        ) {
                            try await self.preparePendingSeededRoot(
                                token: token,
                                bindingFingerprint: bindingFingerprint,
                                standardizedPath: path,
                                hint: hint,
                                startupContext: startupContext
                            )
                        }
                        switch attempt {
                        case let .prepared(preparation):
                            #if DEBUG
                                receiptConsumptionDecision.pendingSeededPreparationResult = .eligible
                                receiptConsumptionDecision.fullCrawlPerformed = false
                                receiptConsumptionDecision.finalObservation = .eligible
                                receiptConsumptionDecision.selectedRoute = .diffSeedServing
                            #endif
                            pendingSeededRootPreparations.append(preparation)
                            continue
                        case let .fallback(reason):
                            #if DEBUG
                                receiptConsumptionDecision.pendingSeededPreparationResult = .fallback(reason)
                            #endif
                            servingFallbackReason = reason
                            materializationHintObservations[path] = .fallback(reason)
                        }
                    }
                }

                if let startupContext {
                    #if DEBUG
                        receiptConsumptionDecision.fullCrawlPerformed = true
                        receiptConsumptionDecision.selectedRoute = .fullCrawl
                    #endif
                    WorkspaceContextStartupInstrumentation.record(
                        .rootLoadStarted,
                        context: startupContext,
                        route: .fullCrawl
                    )
                }
                var isDirectory = ObjCBool(false)
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                      isDirectory.boolValue
                else {
                    throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(path)
                }
                let root: WorkspaceRootRecord
                do {
                    root = try await loadRoot(
                        path: path,
                        kind: .sessionWorktree,
                        respectRepoIgnore: true,
                        respectCursorignore: true,
                        sessionWorktreeReservationToken: token
                    )
                } catch is IgnoreRulePolicyResolutionError {
                    throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(path)
                }
                try Task.checkCancellation()
                guard latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] == generation,
                      let state = rootStatesByID[root.id],
                      state.root.kind == .sessionWorktree,
                      state.root.standardizedFullPath == path
                else {
                    if latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] != generation {
                        throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
                    }
                    throw WorkspaceSessionWorktreeOwnershipError.invalidRootKind(path)
                }
                let ownedRoot = WorkspaceSessionWorktreeOwnedRoot(
                    rootID: root.id,
                    lifetimeID: state.lifetimeID,
                    standardizedPhysicalPath: path
                )
                preparedRoots.append(ownedRoot)
                try convertSessionWorktreeReservationToClaim(
                    token: token,
                    bindingFingerprint: bindingFingerprint,
                    preparedRoots: preparedRoots,
                    ownedRoot: ownedRoot
                )
                try await reconcileAggregateWatcherDemand(rootID: root.id)
                try Task.checkCancellation()
                guard latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] == generation,
                      isRootLifetimeCurrent(rootID: root.id, expectedLifetimeID: state.lifetimeID),
                      let rootCatalogGeneration = catalogGenerationsByRootID[root.id],
                      let appliedIndexGeneration = appliedIndexGenerationsByRootID[root.id]
                else {
                    throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
                }

                let observation: WorkspaceRootMaterializationHintObservation = if let servingFallbackReason {
                    .fallback(servingFallbackReason)
                } else if startupContext?.servingControl == .forceFullCrawl {
                    .fallback(.noReceipt)
                } else if let hint,
                          hint.expectedOwnerBindingGeneration != generation
                          || hint.agentSessionID != ownerID
                          || startupContext?.agentSessionID != ownerID
                {
                    .fallback(.ownerSuperseded)
                } else {
                    await rootMaterializationHintEvaluator.observe(
                        hint,
                        observationEnabled: startupContext?.flags.observeDiffSeededWorktreeStartup ?? false
                    )
                }
                #if DEBUG
                    switch observation {
                    case .observationDisabled:
                        receiptConsumptionDecision.finalObservation = .disabled
                        receiptConsumptionDecision.initialHintObservation = receiptConsumptionDecision.initialHintObservation
                            ?? .disabled
                    case let .fallback(reason):
                        receiptConsumptionDecision.finalObservation = .fallback(reason)
                        receiptConsumptionDecision.initialHintObservation = receiptConsumptionDecision.initialHintObservation
                            ?? .fallback(reason)
                    case .eligible:
                        receiptConsumptionDecision.finalObservation = .eligible
                        receiptConsumptionDecision.initialHintObservation = receiptConsumptionDecision.initialHintObservation
                            ?? .eligible
                    }
                #endif
                if servingFallbackReason == nil,
                   startupContext?.servingControl != .forceFullCrawl,
                   case let .fallback(reason) = observation,
                   let startupContext,
                   startupContext.flags.observeDiffSeededWorktreeStartup
                {
                    WorkspaceContextStartupInstrumentation.record(
                        .shadowVerified,
                        context: startupContext,
                        route: .diffSeedObservation,
                        fallback: reason
                    )
                }
                if servingFallbackReason == nil,
                   startupContext?.servingControl != .forceFullCrawl,
                   case .eligible = observation,
                   let hint,
                   let startupContext,
                   startupContext.flags.observeDiffSeededWorktreeStartup
                {
                    let planningOutcome = await rootSeedPlanner.plan(hint: hint, service: state.service)
                    switch planningOutcome {
                    case let .fallback(reason):
                        WorkspaceContextStartupInstrumentation.record(
                            .shadowVerified,
                            context: startupContext,
                            route: .diffSeedObservation,
                            fallback: reason
                        )
                    case let .planned(planHandle):
                        let authoritativeFileCount = state.fileIDsByRelativePath.values.count(where: {
                            isDiscoverableFileID($0)
                        })
                        let authoritativeFolderCount = state.folderIDsByRelativePath.count(where: { relativePath, folderID in
                            !relativePath.isEmpty && isDiscoverableFolderID(folderID)
                        })
                        var plannedFileCount = 0
                        var plannedFolderCount = 0
                        var matches = true
                        do {
                            let reader = try planHandle.makeReader()
                            while let record = try reader.next() {
                                guard let relativePath = String(data: record.relativePathBytes, encoding: .utf8),
                                      Data(relativePath.utf8) == record.relativePathBytes
                                else {
                                    matches = false
                                    continue
                                }
                                switch record.disposition {
                                case .ordinaryFile:
                                    plannedFileCount += 1
                                    guard let fileID = state.fileIDsByRelativePath[relativePath],
                                          isDiscoverableFileID(fileID)
                                    else { matches = false
                                        continue
                                    }
                                case .ordinaryDirectory:
                                    plannedFolderCount += 1
                                    guard let folderID = state.folderIDsByRelativePath[relativePath],
                                          isDiscoverableFolderID(folderID)
                                    else { matches = false
                                        continue
                                    }
                                case .policyIgnoredTrackedFile:
                                    if let fileID = state.fileIDsByRelativePath[relativePath],
                                       isDiscoverableFileID(fileID)
                                    { matches = false }
                                case .baseTombstone:
                                    break
                                }
                            }
                            matches = matches
                                && reader.validationState == .verified
                                && plannedFileCount == authoritativeFileCount
                                && plannedFolderCount == authoritativeFolderCount
                        } catch {
                            matches = false
                        }
                        WorkspaceContextStartupInstrumentation.recordInventoryComparison(matched: matches)
                        if matches {
                            let scope = WorkspaceRootSeedShadowScope(
                                token: token,
                                bindingFingerprint: bindingFingerprint,
                                rootID: root.id,
                                lifetimeID: state.lifetimeID,
                                standardizedPhysicalPath: path,
                                catalogGeneration: rootCatalogGeneration,
                                appliedIndexGeneration: appliedIndexGeneration
                            )
                            rootSeedShadowPreparations.append(WorkspaceRootSeedShadowPreparation(
                                scope: scope,
                                snapshot: planHandle.snapshot,
                                planHandle: planHandle
                            ))
                            WorkspaceContextStartupInstrumentation.record(
                                .shadowVerified,
                                context: startupContext,
                                route: .diffSeedObservation
                            )
                        } else {
                            WorkspaceContextStartupInstrumentation.record(
                                .shadowVerified,
                                context: startupContext,
                                route: .diffSeedObservation,
                                fallback: .unexplainedFilesystemEntry
                            )
                        }
                    }
                }
                guard latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] == generation,
                      isRootLifetimeCurrent(rootID: root.id, expectedLifetimeID: state.lifetimeID),
                      catalogGenerationsByRootID[root.id] == rootCatalogGeneration,
                      appliedIndexGenerationsByRootID[root.id] == appliedIndexGeneration
                else {
                    materializationHintObservations[path] = .fallback(.serviceIngressGenerationChanged)
                    throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
                }
                materializationHintObservations[path] = observation
            }
            #if DEBUG
                if let startupContext {
                    if pendingSeededRootPreparations.isEmpty {
                        WorkspaceContextStartupInstrumentation.recordReceiptConsumptionDecision(
                            correlationID: startupContext.correlationID,
                            decision: receiptConsumptionDecision
                        )
                    } else {
                        pendingReceiptConsumptionDecisionByToken[token] = (
                            correlationID: startupContext.correlationID,
                            decision: receiptConsumptionDecision
                        )
                    }
                }
            #endif
            return WorkspaceSessionWorktreeOwnershipPreparation(
                token: token,
                bindingFingerprint: bindingFingerprint,
                roots: preparedRoots,
                reusesInstalledOwnership: false,
                materializationHintObservationsByPhysicalRootPath: materializationHintObservations,
                rootSeedShadowPreparations: rootSeedShadowPreparations,
                pendingSeededRootPreparations: pendingSeededRootPreparations
            )
        } catch {
            #if DEBUG
                if let startupContext {
                    WorkspaceContextStartupInstrumentation.recordReceiptConsumptionDecision(
                        correlationID: startupContext.correlationID,
                        decision: receiptConsumptionDecision
                    )
                }
            #endif
            let resources = removeSessionWorktreeOwnershipToken(token)
            await cleanupOrphanedSessionWorktreeResources(resources)
            throw error
        }
    }

    @discardableResult
    func commitSessionWorktreeOwnership(
        _ preparation: WorkspaceSessionWorktreeOwnershipPreparation
    ) async throws -> [WorkspaceSessionWorktreeOwnedRoot] {
        if preparation.reusesInstalledOwnership {
            guard installedSessionWorktreeOwnershipTokenByOwnerID[preparation.token.ownerID] == preparation.token,
                  let record = sessionWorktreeOwnershipRecordsByToken[preparation.token],
                  sessionWorktreeOwnershipRecordIsCurrent(record, ownedBy: preparation.token)
            else {
                throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
            }
            return record.roots
        }
        if !preparation.pendingSeededRootPreparations.isEmpty {
            return try await commitPendingSeededSessionWorktreeOwnership(preparation)
        }
        guard latestSessionWorktreeOwnershipGenerationByOwnerID[preparation.token.ownerID] == preparation.token.generation,
              let record = sessionWorktreeOwnershipRecordsByToken[preparation.token],
              record.bindingFingerprint == preparation.bindingFingerprint,
              record.roots == preparation.roots,
              record.pendingSeededRootIDs == preparation.pendingSeededRootPreparations.map(\.id),
              sessionWorktreeOwnershipRecordIsCurrent(record)
        else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }

        if record.roots.isEmpty {
            installedSessionWorktreeOwnershipTokenByOwnerID.removeValue(forKey: preparation.token.ownerID)
            var releasedResources = removeSessionWorktreeOwnershipToken(preparation.token)
            let previousTokens = sessionWorktreeOwnershipRecordsByToken.keys.filter {
                $0.ownerID == preparation.token.ownerID
            }
            for previousToken in previousTokens {
                releasedResources.append(removeSessionWorktreeOwnershipToken(previousToken))
            }
            scheduleOrphanedSessionWorktreeResourceCleanup(releasedResources)
            return []
        }

        let previousToken = installedSessionWorktreeOwnershipTokenByOwnerID.updateValue(
            preparation.token,
            forKey: preparation.token.ownerID
        )
        var previousResources = SessionWorktreeOwnershipRemoval()
        if let previousToken, previousToken != preparation.token {
            previousResources = removeSessionWorktreeOwnershipToken(previousToken)
        }
        for shadowPreparation in preparation.rootSeedShadowPreparations {
            installRootSeedSearchShadow(shadowPreparation)
        }
        scheduleOrphanedSessionWorktreeResourceCleanup(previousResources)
        return record.roots
    }

    func commitPendingSeededSessionWorktreeOwnership(
        _ preparation: WorkspaceSessionWorktreeOwnershipPreparation
    ) async throws -> [WorkspaceSessionWorktreeOwnedRoot] {
        let pendingIDs = preparation.pendingSeededRootPreparations.map(\.id)
        guard latestSessionWorktreeOwnershipGenerationByOwnerID[preparation.token.ownerID]
            == preparation.token.generation,
            let record = sessionWorktreeOwnershipRecordsByToken[preparation.token],
            record.bindingFingerprint == preparation.bindingFingerprint,
            record.roots == preparation.roots,
            record.pendingSeededRootIDs == pendingIDs,
            sessionWorktreeVisibleRootsAreCurrent(record.roots),
            pendingIDs.allSatisfy({ pendingID in
                guard let pending = pendingSeededRootsByID[pendingID],
                      pending.token == preparation.token,
                      pending.bindingFingerprint == preparation.bindingFingerprint,
                      pending.phase == .readyForCommit,
                      pending.preparedShard != nil,
                      pending.attachment.map({
                          publisherIngressCoordinator.isPublisherIngressOpen($0.subscription)
                      }) == true,
                      pendingSeededRootIDsByStandardizedPath[pending.standardizedPath] == pendingID,
                      rootIDsByStandardizedPath[pending.standardizedPath] == nil,
                      sessionWorktreeReservedPathsByToken[preparation.token]?
                      .contains(pending.standardizedPath) == true
                else { return false }
                return true
            })
        else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }

        // Metadata callbacks may have arrived after preparation returned. Each
        // pending root gets at most the single event-triggered recapture owned by
        // its fence; no timer or polling path is introduced.
        do {
            for pendingID in pendingIDs {
                guard let pending = pendingSeededRootsByID[pendingID],
                      let fence = pending.authorityFence,
                      let authorityClaim = pending.authorityClaim
                else { throw WorkspaceSessionWorktreeOwnershipError.staleUpdate }
                let validated = try await authorityClaim
                    .validatePendingAuthorityFence(replacing: fence)
                try await installValidatedPendingAuthorityFence(
                    validated,
                    pendingID: pendingID,
                    token: preparation.token,
                    standardizedPath: pending.standardizedPath,
                    expectedPhase: .readyForCommit
                )
                WorkspaceContextStartupInstrumentation.recordSeedMetadataRevalidation(
                    used: validated.revalidationUsed
                )
            }
        } catch let error as WorkspaceSessionWorktreeOwnershipError {
            throw error
        } catch {
            return try await fallBackPendingSeededRootsDuringCommit(
                preparation,
                pendingIDs: pendingIDs,
                reason: .authorityUnstable
            )
        }

        // Resume each watcher while its root is still private. Any publication
        // that lands before the ingress handoff invalidates the prepared shard
        // and takes the ordinary one-shot crawl route.
        for pendingID in pendingIDs {
            guard let pending = pendingSeededRootsByID[pendingID] else {
                throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
            }
            guard let proof = await pending.state.service.activateSeededPublication(
                initializationID: pending.initializationID
            ) else {
                return try await fallBackPendingSeededRootsDuringCommit(
                    preparation,
                    pendingIDs: pendingIDs,
                    reason: .watcherActivationFailure
                )
            }
            try requirePendingSeededRootCurrent(
                pendingID,
                token: preparation.token,
                standardizedPath: pending.standardizedPath,
                expectedPhase: .readyForCommit
            )
            pendingSeededRootsByID[pendingID]?.activationProof = proof
            #if DEBUG
                if let pendingSeededRootDidActivateHandler {
                    await pendingSeededRootDidActivateHandler(pending.standardizedPath)
                }
            #endif
            try requirePendingSeededRootCurrent(
                pendingID,
                token: preparation.token,
                standardizedPath: pending.standardizedPath,
                expectedPhase: .readyForCommit
            )
            await publisherIngressCoordinator.waitForCurrentPublisherIngress(
                rootIDs: [pending.state.root.id]
            )
            guard let current = pendingSeededRootsByID[pendingID],
                  current.terminalFallbackReason == nil,
                  await current.state.service.seededPublicationActivationIsCurrent(proof)
            else {
                return try await fallBackPendingSeededRootsDuringCommit(
                    preparation,
                    pendingIDs: pendingIDs,
                    reason: .serviceIngressGenerationChanged
                )
            }
        }

        guard latestSessionWorktreeOwnershipGenerationByOwnerID[preparation.token.ownerID]
            == preparation.token.generation,
            let currentRecord = sessionWorktreeOwnershipRecordsByToken[preparation.token],
            currentRecord.bindingFingerprint == preparation.bindingFingerprint,
            currentRecord.roots == preparation.roots,
            currentRecord.pendingSeededRootIDs == pendingIDs,
            sessionWorktreeVisibleRootsAreCurrent(currentRecord.roots)
        else { throw WorkspaceSessionWorktreeOwnershipError.staleUpdate }

        var pendingRoots: [PendingSeededRoot] = []
        pendingRoots.reserveCapacity(pendingIDs.count)
        for pendingID in pendingIDs {
            guard let pending = pendingSeededRootsByID[pendingID],
                  pending.phase == .readyForCommit,
                  let shard = pending.preparedShard,
                  shard.key.rootID == pending.state.root.id,
                  shard.key.lifetimeID == pending.state.lifetimeID,
                  shard.pathSearchIndex != nil,
                  let attachment = pending.attachment,
                  pending.activationProof != nil,
                  let authorityFence = pending.authorityFence,
                  publisherIngressCoordinator.isPublisherIngressOpen(attachment.subscription),
                  pending.lastAppliedServicePublicationSequence > 0,
                  pending.lastAppliedWatcherWatermark > .zero,
                  rootIDsByStandardizedPath[pending.standardizedPath] == nil
            else { throw WorkspaceSessionWorktreeOwnershipError.staleUpdate }
            guard workspaceStateAuthority
                .pendingInitializationAuthorityFenceIsSynchronouslyCurrent(authorityFence),
                pending.authorityMutationDepth == 0,
                pending.terminalFallbackReason == nil
            else {
                return try await fallBackPendingSeededRootsDuringCommit(
                    preparation,
                    pendingIDs: pendingIDs,
                    reason: .authorityUnstable
                )
            }
            pendingRoots.append(pending)
        }

        var pausedHandoffSubscriptions: [WorkspaceFileSystemIngressCoordinator.Subscription] = []
        defer {
            for subscription in pausedHandoffSubscriptions {
                _ = publisherIngressCoordinator.resumeDrainAfterHandoff(subscription)
            }
        }
        for pending in pendingRoots {
            guard let attachment = pending.attachment else {
                throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
            }
            let root = pending.state.root
            let diagnosticRootToken = pending.state.service.diagnosticRootToken
            let publishedLifetimeID = pending.state.lifetimeID
            let replacement: WorkspaceFileSystemIngressCoordinator.DrainHandler = { [weak self] publication, correlation in
                await self?.handleObservedPublisherFileSystemPublication(
                    publication,
                    root: root,
                    expectedLifetimeID: publishedLifetimeID,
                    publicationCorrelation: correlation,
                    diagnosticRootToken: diagnosticRootToken
                )
            }
            if !publisherIngressCoordinator.pauseDrainAndReplaceHandler(
                attachment.subscription,
                drainHandler: replacement
            ) {
                await publisherIngressCoordinator.waitForCurrentPublisherIngress(rootIDs: [root.id])
                guard pendingSeededRootsByID[pending.id]?.terminalFallbackReason == nil,
                      publisherIngressCoordinator.pauseDrainAndReplaceHandler(
                          attachment.subscription,
                          drainHandler: replacement
                      )
                else {
                    for subscription in pausedHandoffSubscriptions {
                        _ = publisherIngressCoordinator.resumeDrainAfterHandoff(subscription)
                    }
                    return try await fallBackPendingSeededRootsDuringCommit(
                        preparation,
                        pendingIDs: pendingIDs,
                        reason: .serviceIngressGenerationChanged
                    )
                }
            }
            pausedHandoffSubscriptions.append(attachment.subscription)
        }

        for pending in pendingRoots {
            guard let proof = pending.activationProof,
                  await pending.state.service.seededPublicationActivationIsCurrent(proof),
                  pendingSeededRootIsCurrent(
                      pending.id,
                      token: preparation.token,
                      standardizedPath: pending.standardizedPath,
                      expectedPhase: .readyForCommit
                  )
            else {
                for subscription in pausedHandoffSubscriptions {
                    _ = publisherIngressCoordinator.resumeDrainAfterHandoff(subscription)
                }
                return try await fallBackPendingSeededRootsDuringCommit(
                    preparation,
                    pendingIDs: pendingIDs,
                    reason: .serviceIngressGenerationChanged
                )
            }
        }

        guard pendingRoots.compactMap(\.authorityFence).count == pendingRoots.count else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }
        let publicationFences = pendingRoots.compactMap(\.authorityFence)

        // Keep the authority permit and visible-state assignment synchronous.
        // Existing drain/path work may be enqueued here, but must not re-enter
        // publication state or these locks before the assignment completes.
        var installedRoots = currentRecord.roots
        var newlyPublishedRootIDs = Set<UUID>()
        var newlyPublishedPaths: [String] = []
        var pendingServices: [(
            rootID: UUID,
            lifetimeID: UUID,
            service: FileSystemService,
            activationProof: FileSystemSeedPublicationActivationProof,
            context: WorktreeStartupContext
        )] = []
        var previousToken: WorkspaceSessionWorktreeOwnershipToken?
        let didPublish = withSeededPublicationRecoveryPermits(pendingRoots) {
            workspaceStateAuthority.withPendingInitializationAuthorityPublicationPermit(
                publicationFences
            ) {
                guard !Task.isCancelled,
                      latestSessionWorktreeOwnershipGenerationByOwnerID[preparation.token.ownerID]
                      == preparation.token.generation,
                      sessionWorktreeOwnershipRecordsByToken[preparation.token]?.pendingSeededRootIDs == pendingIDs,
                      pendingRoots.allSatisfy({ pending in
                          guard let fence = pending.authorityFence,
                                let current = pendingSeededRootsByID[pending.id]
                          else { return false }
                          return current.phase == .readyForCommit
                              && current.authorityFence == fence
                              && current.authorityInvalidationGeneration == fence.lease.invalidationGeneration
                              && current.authorityAcceptedMetadataWatermark == fence.acceptedMetadataWatermark
                              && current.authorityMutationDepth == 0
                              && current.terminalFallbackReason == nil
                      }),
                      pausedHandoffSubscriptions.allSatisfy({
                          publisherIngressCoordinator.resumeDrainAfterHandoff($0)
                      })
                else { return false }

                for pending in pendingRoots {
                    guard let fence = pending.authorityFence,
                          let authorityClaim = pending.authorityClaim,
                          let activationProof = pending.activationProof
                    else { return false }
                    let root = pending.state.root
                    let ownedRoot = WorkspaceSessionWorktreeOwnedRoot(
                        rootID: root.id,
                        lifetimeID: pending.state.lifetimeID,
                        standardizedPhysicalPath: pending.standardizedPath
                    )
                    commit(pending.indexes)
                    rootLifetimeTokensByID.updateValue(WorkspaceContextRootLifetimeToken(), forKey: root.id)?.revoke()
                    rootIDsByStandardizedPath[pending.standardizedPath] = root.id
                    rootStatesByID[root.id] = pending.state
                    rootLoadConfigurationsByPath[pending.standardizedPath] = pending.loadConfiguration
                    rootLoadOrder.append(root.id)
                    appliedIndexGenerationsByRootID[root.id] = 0
                    catalogGenerationsByRootID[root.id] = 0
                    publishedRootCatalogShardsByRootID[root.id] = pending.preparedShard
                    rootCatalogShardDeltaStatesByRootID[root.id] = RootCatalogShardDeltaState(
                        lifetimeID: pending.state.lifetimeID,
                        lastAppliedIndexGeneration: 0,
                        isDirty: false,
                        capability: .recordsAndPathIndexes
                    )
                    if let shard = pending.preparedShard {
                        registerPublishedRootCatalogShard(shard, kind: .authoritative)
                    }
                    if let attachment = pending.attachment {
                        watcherPublisherAttachmentsByKey[WatcherInfrastructureKey(
                            rootID: root.id,
                            lifetimeID: pending.state.lifetimeID
                        )] = attachment
                    }
                    let lifetimeKey = SessionWorktreeRootLifetimeKey(
                        rootID: root.id,
                        lifetimeID: pending.state.lifetimeID
                    )
                    sessionWorktreeOwnershipTokensByRootLifetime[lifetimeKey, default: []]
                        .insert(preparation.token)
                    removeSessionWorktreeReservation(
                        standardizedPath: pending.standardizedPath,
                        token: preparation.token
                    )
                    installedRoots.append(ownedRoot)
                    newlyPublishedRootIDs.insert(root.id)
                    newlyPublishedPaths.append(pending.standardizedPath)
                    pendingServices.append((
                        rootID: root.id,
                        lifetimeID: pending.state.lifetimeID,
                        service: pending.state.service,
                        activationProof: activationProof,
                        context: pending.startupContext
                    ))
                    publishedSeededAuthorityFencesByRootID[root.id] = fence
                    publishedSeededAuthorityClaimsByRootID[root.id] = authorityClaim
                    publishedSeededAuthorityStatesByRootID[root.id] = PublishedSeededAuthorityState(
                        epoch: 0,
                        pendingInvalidationGeneration: nil,
                        pendingAcceptedMetadataWatermark: fence.acceptedMetadataWatermark,
                        activeMutationDepth: 0,
                        isBlocked: false,
                        isReconciling: false,
                        reconciliationFailed: false,
                        fullCrawlAttemptedGeneration: nil,
                        fullCrawlCompletedGeneration: nil
                    )
                    pendingSeededRootsByID.removeValue(forKey: pending.id)
                    pendingSeededRootIDsByStandardizedPath.removeValue(forKey: pending.standardizedPath)
                    #if DEBUG
                        rootCrawlCountsByRootID[root.id] = 0
                    #endif
                }
                sessionWorktreeOwnershipRecordsByToken[preparation.token] = SessionWorktreeOwnershipRecord(
                    bindingFingerprint: preparation.bindingFingerprint,
                    roots: installedRoots,
                    pendingSeededRootIDs: []
                )
                previousToken = installedSessionWorktreeOwnershipTokenByOwnerID.updateValue(
                    preparation.token,
                    forKey: preparation.token.ownerID
                )
                return true
            }
        } ?? false

        guard didPublish else {
            for subscription in pausedHandoffSubscriptions {
                _ = publisherIngressCoordinator.resumeDrainAfterHandoff(subscription)
            }
            return try await fallBackPendingSeededRootsDuringCommit(
                preparation,
                pendingIDs: pendingIDs,
                reason: .authorityUnstable
            )
        }

        // The visibility assignment above is linearized by the recovery and authority
        // permits. Invalidate the derived path cache synchronously afterward, before any
        // actor suspension can expose subsequent work.
        invalidatePathMatchSnapshot(
            affectedRootKinds: [.sessionWorktree],
            reason: .rootLoad,
            affectedRootIDs: newlyPublishedRootIDs
        )

        var previousResources = SessionWorktreeOwnershipRemoval()
        if let previousToken, previousToken != preparation.token {
            previousResources = removeSessionWorktreeOwnershipToken(previousToken)
        }
        for shadowPreparation in preparation.rootSeedShadowPreparations {
            installRootSeedSearchShadow(shadowPreparation)
        }

        // Watchers were activated and revalidated while private. Publication has
        // already linearized; a wrap observed during awaited finalization is an
        // owner-recovery outcome, never a stale-update error for a visible root.
        var postCommitRecoveryRoots: [(UUID, UUID, FileSystemService)] = []
        for pendingService in pendingServices {
            let finalized = await pendingService.service.finalizeSeededPublication(
                pendingService.activationProof
            )
            if !finalized,
               isRootLifetimeCurrent(
                   rootID: pendingService.rootID,
                   expectedLifetimeID: pendingService.lifetimeID
               ),
               rootStatesByID[pendingService.rootID]?.service === pendingService.service,
               hasAggregateWatcherDemand(
                   rootID: pendingService.rootID,
                   lifetimeID: pendingService.lifetimeID
               )
            {
                postCommitRecoveryRoots.append((
                    pendingService.rootID,
                    pendingService.lifetimeID,
                    pendingService.service
                ))
            }
            WorkspaceContextStartupInstrumentation.record(
                .seedPublished,
                context: pendingService.context,
                route: .diffSeedServing
            )
        }
        for (rootID, lifetimeID, service) in postCommitRecoveryRoots {
            await recoverActiveWatcherIfNeeded(
                rootID: rootID,
                expectedLifetimeID: lifetimeID,
                service: service
            )
        }
        #if DEBUG
            if let pendingDecision = pendingReceiptConsumptionDecisionByToken.removeValue(
                forKey: preparation.token
            ) {
                WorkspaceContextStartupInstrumentation.recordReceiptConsumptionDecision(
                    correlationID: pendingDecision.correlationID,
                    decision: pendingDecision.decision
                )
            }
        #endif
        for path in newlyPublishedPaths {
            finishPendingSeededRootVisibility(path: path)
        }
        for pending in pendingRoots {
            let rootEpoch = WorkspaceCodemapRootEpoch(
                rootID: pending.state.root.id,
                rootLifetimeID: pending.state.lifetimeID
            )
            recordCodemapRootReadyForGraphIndexBuild(rootEpoch: rootEpoch)
            publishCodemapRootStatusesIfChanged()
            scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: rootEpoch)
        }
        scheduleOrphanedSessionWorktreeResourceCleanup(previousResources)
        return installedRoots
    }

    func fallBackPendingSeededRootsDuringCommit(
        _ preparation: WorkspaceSessionWorktreeOwnershipPreparation,
        pendingIDs: [WorkspacePendingSeededRootID],
        reason: WorkspaceRootSeedFallbackReason
    ) async throws -> [WorkspaceSessionWorktreeOwnedRoot] {
        guard latestSessionWorktreeOwnershipGenerationByOwnerID[preparation.token.ownerID]
            == preparation.token.generation
        else { throw WorkspaceSessionWorktreeOwnershipError.staleUpdate }
        let pending = pendingIDs.compactMap { pendingSeededRootsByID[$0] }
        guard pending.count == pendingIDs.count else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }
        for root in pending {
            await fallBackPendingSeededRoot(
                root.id,
                reason: reason,
                startupContext: root.startupContext
            )
        }

        var roots = sessionWorktreeOwnershipRecordsByToken[preparation.token]?.roots ?? []
        for root in pending {
            guard latestSessionWorktreeOwnershipGenerationByOwnerID[preparation.token.ownerID]
                == preparation.token.generation
            else { throw WorkspaceSessionWorktreeOwnershipError.staleUpdate }
            WorkspaceContextStartupInstrumentation.record(
                .rootLoadStarted,
                context: root.startupContext,
                route: .fullCrawl
            )
            let loaded = try await loadRoot(
                path: root.standardizedPath,
                kind: .sessionWorktree,
                respectRepoIgnore: true,
                respectCursorignore: true,
                sessionWorktreeReservationToken: preparation.token
            )
            guard let loadedState = rootStatesByID[loaded.id] else {
                throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
            }
            let owned = WorkspaceSessionWorktreeOwnedRoot(
                rootID: loaded.id,
                lifetimeID: loadedState.lifetimeID,
                standardizedPhysicalPath: root.standardizedPath
            )
            roots.append(owned)
            try convertSessionWorktreeReservationToClaim(
                token: preparation.token,
                bindingFingerprint: preparation.bindingFingerprint,
                preparedRoots: roots,
                ownedRoot: owned
            )
            try await reconcileAggregateWatcherDemand(rootID: loaded.id)
        }
        let replacement = WorkspaceSessionWorktreeOwnershipPreparation(
            token: preparation.token,
            bindingFingerprint: preparation.bindingFingerprint,
            roots: roots,
            reusesInstalledOwnership: false,
            materializationHintObservationsByPhysicalRootPath:
            preparation.materializationHintObservationsByPhysicalRootPath,
            rootSeedShadowPreparations: preparation.rootSeedShadowPreparations
        )
        let committedRoots = try await commitSessionWorktreeOwnership(replacement)
        #if DEBUG
            if var pendingDecision = pendingReceiptConsumptionDecisionByToken.removeValue(
                forKey: preparation.token
            ) {
                pendingDecision.decision.pendingSeededPreparationResult = .fallback(reason)
                pendingDecision.decision.fullCrawlPerformed = true
                pendingDecision.decision.finalObservation = .fallback(reason)
                pendingDecision.decision.selectedRoute = .fullCrawl
                WorkspaceContextStartupInstrumentation.recordReceiptConsumptionDecision(
                    correlationID: pendingDecision.correlationID,
                    decision: pendingDecision.decision
                )
            }
        #endif
        return committedRoots
    }
}
