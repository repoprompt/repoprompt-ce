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
    func persistAgentAdmission(
        _ identity: AgentProvisionalAdmissionIdentity,
        source: WorkspaceSaveSource = .agentSessionLifecycleAdmission,
        timing: WorkspaceAgentAdmissionTiming? = nil
    ) async -> AgentAdmissionPersistenceReceipt {
        // The initiating admission owns this unpublished proposal. A peer catalog refresh
        // may legitimately replace the window projection; it never inherits the proposal.
        let activation = rootActivationGeneration
        let provisionalTab: ComposeTabState? = workspace(withID: identity.workspaceID).flatMap { local in
            guard !local.isEphemeral,
                  WorkspaceAgentAdmissionDocument.recoveryProjection(in: local, identity: identity).containsIdentity else { return nil }
            return local.composeTabs.first(where: { $0.id == identity.tabID })
        }
        func ownsActivation() -> Bool {
            !Task.isCancelled && !isPreparingForWindowClose && !isSwitchingWorkspace
                && activeWorkspaceID == identity.workspaceID && rootActivationGeneration == activation
        }
        let receipt = await persistAgentAdmissionAttempt(identity, source: source, timing: timing)
        // A pre-commit conflict may have been a peer's ordinary save. Reconcile through the
        // existing document/protected-identity owner once, then save the same provisional tab.
        // A working commit (including one later superseded) belongs to recovery, never replay.
        guard receipt.commitEvidence == .none, !receipt.outcome.workingCommitted,
              receipt.outcome.normalizedFailureCategory == .authorityRevisionConflict
              || receipt.outcome.normalizedFailureCategory == .workspaceChanged,
              ownsActivation(), let provisionalTab,
              let client = domainWorkspaceAuthorityClient,
              let refresh = domainCatalogRefreshAwaiter,
              let before = await client.canonicalWorkspaceSnapshot(identity.workspaceID),
              ownsActivation(), before.health.acceptsMutations, before.revisions.dirtyRevision == nil,
              let canonicalBefore = try? Self.decodeDomainWorkspaceProjection(before.document),
              case .absent = WorkspaceAgentAdmissionDocument.recoveryProjection(in: canonicalBefore, identity: identity)
        else { return receipt }
        timing?.begin(.catalogRefresh)
        let didRefresh = await refresh()
        timing?.end()
        guard didRefresh, ownsActivation(),
              let after = await client.canonicalWorkspaceSnapshot(identity.workspaceID),
              ownsActivation(), after.health.acceptsMutations,
              let canonicalAfter = try? Self.decodeDomainWorkspaceProjection(after.document)
        else { return receipt }

        // An own save may have settled while projection was awaited. Exact canonical evidence
        // is stronger than the lost response; do not publish the same identity again.
        if WorkspaceAgentAdmissionDocument.recoveryProjection(in: canonicalAfter, identity: identity).containsIdentity {
            let evidence: AgentAdmissionPersistenceCommitEvidence = after.revisions.dirtyRevision == nil
                ? .saved(revision: after.revisions.savedRevision, digest: after.document.contentDigest)
                : .canonicalWorking(revision: after.revisions.workingRevision, digest: after.document.contentDigest)
            return AgentAdmissionPersistenceReceipt(outcome: receipt.outcome, commitEvidence: evidence)
        }
        guard ownsActivation(), after.revisions.dirtyRevision == nil,
              case .absent = WorkspaceAgentAdmissionDocument.recoveryProjection(in: canonicalAfter, identity: identity),
              let index = workspaces.firstIndex(where: { $0.id == identity.workspaceID && !$0.isEphemeral }),
              let baseline = fullDocumentWriteBaseline(workspaceID: identity.workspaceID),
              baseline.workingRevision == after.revisions.workingRevision,
              baseline.contentDigest == after.document.contentDigest,
              baseline.fileURL == after.document.fileURL
        else { return receipt }
        let current = workspaces[index]
        switch WorkspaceAgentAdmissionDocument.recoveryProjection(in: current, identity: identity) {
        case .absent:
            workspaces[index].composeTabs.append(provisionalTab)
        case .removed:
            guard current.composeTabs.first(where: { $0.id == identity.tabID }) == provisionalTab else { return receipt }
        case .conflict:
            return receipt
        }
        guard ownsActivation() else { return receipt }
        markWorkspaceDirty(workspaceID: identity.workspaceID)
        return await persistAgentAdmissionAttempt(identity, source: source, timing: timing)
    }

    private func persistAgentAdmissionAttempt(
        _ identity: AgentProvisionalAdmissionIdentity,
        source: WorkspaceSaveSource,
        timing: WorkspaceAgentAdmissionTiming?
    ) async -> AgentAdmissionPersistenceReceipt {
        timing?.recordSaveAttempt()
        let outcome = await pollAndSaveStateWithOutcomeAsync(
            workspaceID: identity.workspaceID,
            source: source,
            allowRetainedAgentAdmissionRecoveryRetry: false,
            publishWorkingCapture: false,
            requiringAgentAdmission: identity
        )
        guard let workspace = workspace(withID: identity.workspaceID), !workspace.isEphemeral else {
            return AgentAdmissionPersistenceReceipt(outcome: outcome, commitEvidence: .none)
        }

        #if DEBUG
            if await agentAdmissionPersistenceVerificationHandlerForTesting?(
                identity.workspaceID
            ) == false {
                return AgentAdmissionPersistenceReceipt(outcome: outcome, commitEvidence: .none)
            }
        #endif

        if let domainWorkspaceAuthorityClient,
           let snapshot = await domainWorkspaceAuthorityClient.canonicalWorkspaceSnapshot(identity.workspaceID),
           let canonical = try? Self.decodeDomainWorkspaceProjection(snapshot.document),
           WorkspaceAgentAdmissionDocument.recoveryProjection(in: canonical, identity: identity).containsIdentity
        {
            let evidence: AgentAdmissionPersistenceCommitEvidence = if snapshot.revisions.dirtyRevision == nil {
                .saved(
                    revision: snapshot.revisions.savedRevision,
                    digest: snapshot.document.contentDigest
                )
            } else {
                .canonicalWorking(
                    revision: snapshot.revisions.workingRevision,
                    digest: snapshot.document.contentDigest
                )
            }
            return AgentAdmissionPersistenceReceipt(outcome: outcome, commitEvidence: evidence)
        }

        guard domainWorkspaceAuthorityClient == nil,
              outcome.acceptedForLifecycleAdmission,
              let data = try? Data(contentsOf: workspaceFileURL(for: workspace)),
              let persisted = try? Self.decodeDomainWorkspaceProjection(
                  documentBytes: data,
                  fileURL: workspaceFileURL(for: workspace)
              ),
              WorkspaceAgentAdmissionDocument.recoveryProjection(in: persisted, identity: identity).containsIdentity,
              let document = try? DomainWorkspaceDocument.decode(
                  documentBytes: data,
                  fileURL: workspaceFileURL(for: workspace)
              )
        else {
            return AgentAdmissionPersistenceReceipt(outcome: outcome, commitEvidence: .none)
        }
        return AgentAdmissionPersistenceReceipt(
            outcome: outcome,
            commitEvidence: .saved(revision: nil, digest: document.contentDigest)
        )
    }

    func recoverProvisionalAgentAdmission(
        _ identity: AgentProvisionalAdmissionIdentity
    ) async -> AgentAdmissionRecoveryOutcome {
        await recoverProvisionalAgentAdmission(identity, mutation: .removeTab)
    }

    func recoverProvisionalAgentSessionBinding(
        _ identity: AgentProvisionalAdmissionIdentity
    ) async -> AgentAdmissionRecoveryOutcome {
        await recoverProvisionalAgentAdmission(identity, mutation: .clearBinding(.init()))
    }

    func recoverProvisionalAgentAdmission(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation
    ) async -> AgentAdmissionRecoveryOutcome {
        let key = AgentAdmissionRecoveryKey(identity: identity, mutation: mutation)
        if let existing = agentAdmissionRecoveryTasks[key] {
            #if DEBUG
                await agentAdmissionRecoveryDidCoalesceHandlerForTesting?(identity)
            #endif
            return await existing.task.value
        }
        // Joining a recovery must not restore an identity that was released while it was suspended.
        agentAdmissionRecoveryOwners.insert(identity)
        let token = UUID()
        let task = Task<AgentAdmissionRecoveryOutcome, Never> { @MainActor [weak self] in
            guard let self else {
                return AgentAdmissionRecoveryOutcome.failed(.workspaceChanged)
            }
            return await performProvisionalAgentAdmissionRecovery(key)
        }
        agentAdmissionRecoveryTasks[key] = (token, task)
        let outcome = await task.value
        if agentAdmissionRecoveryTasks[key]?.token == token {
            agentAdmissionRecoveryTasks.removeValue(forKey: key)
        }
        switch outcome {
        case .retryablePartial, .failed, .blockedManual:
            break
        case .recovered, .alreadyRecovered, .localOnly, .ownershipChanged:
            finishProvisionalAgentAdmissionRecovery(identity)
        }
        return outcome
    }

    func finishProvisionalAgentAdmissionRecovery(
        _ identity: AgentProvisionalAdmissionIdentity
    ) {
        agentAdmissionRecoveryOwners.remove(identity)
        agentAdmissionRecoveryWorkingCommits = agentAdmissionRecoveryWorkingCommits.filter {
            $0.key.identity != identity
        }
    }

    private struct InMemoryAdmissionRemoval {
        let workspaceIndex: Int
        let stateVersion: Int
    }

    private struct PreparedInMemoryAdmissionRemoval {
        let workspaceIndex: Int
        let recoveredWorkspace: WorkspaceModel?
        let promptMutation: PromptAdmissionRecoveryMutation?
        let stateVersion: Int
    }

    private enum PromptAdmissionRecoveryMutation {
        case remove(PromptViewModel.ProvisionalAgentAdmissionProjectionRemoval)
        case replace(WorkspaceModel)
    }

    private func prepareProvisionalAdmissionRemovalFromMemory(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation
    ) -> PreparedInMemoryAdmissionRemoval? {
        guard let index = workspaceIndex(for: identity.workspaceID) else { return nil }
        let projection = WorkspaceAgentAdmissionDocument.recoveryProjection(
            in: workspaces[index],
            identity: identity,
            mutation: mutation
        )
        let recoveredWorkspace: WorkspaceModel?
        switch projection {
        case .conflict: return nil
        case .absent: recoveredWorkspace = nil
        case let .removed(recovered): recoveredWorkspace = recovered
        }
        let promptMutation: PromptAdmissionRecoveryMutation?
        if activeWorkspaceID == identity.workspaceID {
            switch mutation {
            case .removeTab:
                guard let prepared = promptViewModel.prepareProvisionalAgentAdmissionProjectionRemoval(identity)
                else { return nil }
                promptMutation = .remove(prepared)
            case .clearBinding:
                var live = workspaces[index]
                live.composeTabs = promptViewModel.currentComposeTabs
                live.stashedTabs = promptViewModel.currentStashedTabs
                live.activeComposeTabID = promptViewModel.activeComposeTabID
                switch WorkspaceAgentAdmissionDocument.recoveryProjection(
                    in: live,
                    identity: identity,
                    mutation: mutation
                ) {
                case .conflict:
                    return nil
                case .absent:
                    promptMutation = nil
                case let .removed(recovered):
                    promptMutation = .replace(recovered)
                }
            }
        } else {
            promptMutation = nil
        }
        return PreparedInMemoryAdmissionRemoval(
            workspaceIndex: index,
            recoveredWorkspace: recoveredWorkspace,
            promptMutation: promptMutation,
            stateVersion: stateVersionByWorkspaceID[identity.workspaceID, default: 0]
        )
    }

    private func applyProvisionalAdmissionRemovalFromMemory(
        _ removal: PreparedInMemoryAdmissionRemoval,
        identity: AgentProvisionalAdmissionIdentity
    ) -> InMemoryAdmissionRemoval? {
        guard workspaces.indices.contains(removal.workspaceIndex),
              workspaces[removal.workspaceIndex].id == identity.workspaceID
        else { return nil }
        if let recoveredWorkspace = removal.recoveredWorkspace {
            workspaces[removal.workspaceIndex] = recoveredWorkspace
        }
        if let promptMutation = removal.promptMutation {
            switch promptMutation {
            case let .remove(promptRemoval):
                promptViewModel.applyProvisionalAgentAdmissionProjectionRemoval(promptRemoval)
            case let .replace(workspace):
                promptViewModel.loadComposeTabsFromWorkspace(workspace)
            }
        }
        return InMemoryAdmissionRemoval(
            workspaceIndex: removal.workspaceIndex,
            stateVersion: removal.stateVersion
        )
    }

    private func removeProvisionalAdmissionFromMemory(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation
    ) -> InMemoryAdmissionRemoval? {
        guard let removal = prepareProvisionalAdmissionRemovalFromMemory(
            identity,
            mutation: mutation
        ) else { return nil }
        return applyProvisionalAdmissionRemovalFromMemory(removal, identity: identity)
    }

    /// Recovery must not race pre-rollback state (which can still contain the provisional tab)
    /// into canonical after it rolls back. It supersedes this window's own saves rather than
    /// cancelling them (#1089): a save that has not reached its authority write bails before
    /// writing, and one already writing completes before recovery reads canonical state, which
    /// recovery handles whether or not those bytes contain the provisional identity.
    private func drainWorkingCommitsForAdmissionRecovery(workspaceID: UUID) async {
        ownSaveFenceByWorkspaceID[workspaceID, default: 0] &+= 1
        if activeWorkspaceID == workspaceID || pollTimerSaveWorkspaceID == workspaceID {
            pollTimerSaveGeneration &+= 1
        }
        let ownSaves = ownTrackedSaveTasks(workspaceID: workspaceID)
        #if DEBUG
            agentAdmissionRecoveryWillDrainOwnSavesHandlerForTesting?(workspaceID, ownSaves.count)
        #endif
        // A delayed working commit is not a save and may still carry pre-rollback bytes. It is
        // cancelled; if its bytes already landed, its provenance lets the next save converge them.
        domainWorkingCommitGeneration[workspaceID, default: 0] &+= 1
        if let pending = domainWorkingCommitTasks.removeValue(forKey: workspaceID) {
            pending.cancel()
            await pending.value
        }
        for task in ownSaves {
            await task.value
        }
    }

    func agentAdmissionRecoveryOwnsWorkspace(_ workspaceID: UUID) -> Bool {
        agentAdmissionRecoveryOwners.contains {
            $0.workspaceID == workspaceID
        }
    }

    func abandonAgentAdmissionRecoveryWorkingCommits(workspaceID: UUID) {
        agentAdmissionRecoveryWorkingCommits = agentAdmissionRecoveryWorkingCommits.filter {
            $0.key.identity.workspaceID != workspaceID
        }
    }

    private func retainAgentAdmissionRecoveryWorkingCommit(
        _ commit: AgentAdmissionRecoveryWorkingCommit,
        for key: AgentAdmissionRecoveryKey
    ) {
        abandonAgentAdmissionRecoveryWorkingCommits(workspaceID: key.identity.workspaceID)
        agentAdmissionRecoveryWorkingCommits[key] = commit
    }

    private func performProvisionalAgentAdmissionRecovery(
        _ key: AgentAdmissionRecoveryKey
    ) async -> AgentAdmissionRecoveryOutcome {
        let identity = key.identity
        let mutation = key.mutation
        guard let workspace = workspace(withID: identity.workspaceID) else {
            return .failed(.workspaceChanged)
        }
        if workspace.isEphemeral {
            guard removeProvisionalAdmissionFromMemory(identity, mutation: mutation) != nil else {
                return .ownershipChanged
            }
            return .localOnly
        }
        guard let domainWorkspaceAuthorityClient else {
            return await recoverLegacyProvisionalAgentAdmission(key)
        }

        #if DEBUG
            if let injectedFailure = agentAdmissionRecoveryFailureCategoryHandlerForTesting?(
                identity.workspaceID
            ) {
                return .failed(injectedFailure)
            }
        #endif

        #if DEBUG
            let hooks = WorkspaceAgentAdmissionRecovery.Hooks(
                allowWorkingSave: { await self.agentAdmissionRecoveryWorkingCommitHandlerForTesting?(identity.workspaceID, $0) ?? true },
                observeSaveResponse: { await self.agentAdmissionRecoverySaveResponseHandlerForTesting?(identity.workspaceID, $0) ?? true },
                allowReplacementPreparation: { self.agentAdmissionRecoveryReplacementPreparationHandlerForTesting?(identity.workspaceID) ?? true },
                interceptReplacement: { await self.agentAdmissionRecoveryReplacementDispatchHandlerForTesting?(identity.workspaceID, $0) },
                observeReplacementResponse: { await self.agentAdmissionRecoveryReplacementResponseHandlerForTesting?(identity.workspaceID, $0) ?? true },
                allowCanonicalRead: { await self.agentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting?(identity.workspaceID) ?? true }
            )
        #else
            let hooks = WorkspaceAgentAdmissionRecovery.Hooks()
        #endif
        return await WorkspaceAgentAdmissionRecovery.recover(
            identity: identity, mutation: mutation,
            store: domainWorkspaceAuthorityClient.store,
            origin: .appPresentation(windowID: domainWorkspaceAuthorityClient.windowID),
            decode: { try Self.decodeDomainWorkspaceProjection($0) },
            workingCommit: .init(
                read: { self.agentAdmissionRecoveryWorkingCommits[key] },
                record: { self.retainAgentAdmissionRecoveryWorkingCommit($0, for: key) },
                forget: { self.agentAdmissionRecoveryWorkingCommits.removeValue(forKey: key) }
            ),
            projection: .init(
                drainWrites: { await self.drainWorkingCommitsForAdmissionRecovery(workspaceID: identity.workspaceID) },
                remove: { self.removeProvisionalAdmissionFromMemory(identity, mutation: mutation) },
                prepareWrite: { self.prepareAdmissionRecoveryProjectionWrite(workspaceID: identity.workspaceID, snapshot: $0) },
                observeOutcome: { self.applyDomainAuthorityOutcome($0, workspaceID: identity.workspaceID) },
                reconcile: {
                    self.reconcileRecoveredAdmission(identity, mutation: mutation, removal: $0, snapshot: $1)
                },
                resolveConflict: {
                    self.terminalRecoveryOutcomeForCanonicalConflict(
                        identity, mutation: mutation, removal: $0, canonical: $1, snapshot: $2
                    )
                },
                canContinue: { self.agentAdmissionRecoveryOwners.contains(identity) }
            ),
            hooks: hooks
        )
    }

    private func prepareAdmissionRecoveryProjectionWrite(
        workspaceID: UUID,
        snapshot: DomainWorkspaceSnapshot
    ) -> WorkspaceAgentAdmissionRecovery.ProjectionWrite {
        let baseline = fullDocumentWriteBaseline(workspaceID: workspaceID).flatMap { baseline in
            baseline.workingRevision == snapshot.revisions.workingRevision
                && baseline.contentDigest == snapshot.document.contentDigest
                && baseline.fileURL == snapshot.document.fileURL ? baseline : nil
        }
        return .init(
            register: { recovered, operationID, preparedDigest in
                if let baseline, self.fullDocumentWriteBaseline(workspaceID: workspaceID) == baseline {
                    // Only carry forward an adopted ancestor, not unrelated unprojected bytes.
                    try? self.registerPendingFullDocumentWrite(
                        recovered, baseline: baseline,
                        operationIDs: [operationID], permitsLocalDescendants: true,
                        preparedDigest: preparedDigest
                    )
                }
                return { self.pendingFullDocumentWrites.removeValue(forKey: operationID) }
            },
            didReadCanonical: { working, operationID in
                guard self.pendingFullDocumentWriteMatches(
                    operationID: operationID, workspaceID: workspaceID,
                    workingRevision: working.revisions.workingRevision, digest: working.document.contentDigest
                ) else { return }
                // Only exact canonical evidence resolves a lost response.
                self.applyDomainAuthorityBaseline(
                    workspaceID: workspaceID, revisions: working.revisions,
                    digest: working.document.contentDigest, health: working.health,
                    catalogRevision: self.domainWorkspaceCatalogRevision
                )
                self.adoptFullDocumentBaseline(
                    workspaceID: workspaceID, revisions: working.revisions,
                    digest: working.document.contentDigest, fileURL: working.document.fileURL
                )
            }
        )
    }

    private func reconcileRecoveredAdmission(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation,
        removal: InMemoryAdmissionRemoval?,
        snapshot: DomainWorkspaceSnapshot
    ) {
        let stateVersionUnchanged = removal.map {
            stateVersionByWorkspaceID[identity.workspaceID, default: 0] == $0.stateVersion
        } == true
        var appliedCanonicalToUnchangedState = false
        var localMatchesCanonical = false
        if stateVersionUnchanged,
           let index = removal?.workspaceIndex,
           workspaces.indices.contains(index),
           workspaces[index].id == identity.workspaceID,
           let canonical = try? Self.decodeDomainWorkspaceProjection(snapshot.document),
           case .absent = WorkspaceAgentAdmissionDocument.recoveryProjection(
               in: canonical,
               identity: identity,
               mutation: mutation
           )
        {
            let reconciled = reconcilingDraftsAfterAdmission(
                in: canonical, from: workspaces[index], excluding: identity.tabID
            )
            workspaces[index] = reconciled
            appliedCanonicalToUnchangedState = true
            localMatchesCanonical = reconciled == canonical
        } else if removal != nil {
            _ = removeProvisionalAdmissionFromMemory(identity, mutation: mutation)
        }
        applyDomainAuthorityBaseline(
            workspaceID: identity.workspaceID,
            revisions: snapshot.revisions,
            digest: snapshot.document.contentDigest,
            health: snapshot.health,
            catalogRevision: domainWorkspaceCatalogRevision
        )
        if appliedCanonicalToUnchangedState {
            invalidateFullDocumentAdoption(workspaceID: identity.workspaceID)
            adoptFullDocumentBaseline(
                workspaceID: identity.workspaceID,
                revisions: snapshot.revisions,
                digest: snapshot.document.contentDigest,
                fileURL: snapshot.document.fileURL
            )
        }
        if let removal,
           localMatchesCanonical,
           snapshot.revisions.dirtyRevision == nil
        {
            lastSavedVersionByWorkspaceID[identity.workspaceID] = removal.stateVersion
            markLocalModelMatchesSavedCanonical(workspaceID: identity.workspaceID)
        }
        WorkspaceFileDecodeCache.shared.invalidate(url: snapshot.document.fileURL)
    }

    private static func canonicalAdmissionSuccessor(
        in canonical: WorkspaceModel,
        identity: AgentProvisionalAdmissionIdentity
    ) -> (tab: ComposeTabState, index: Int)? {
        let matches = canonical.composeTabs.indices.filter {
            canonical.composeTabs[$0].id == identity.tabID
        }
        guard matches.count == 1,
              let index = matches.first,
              canonical.composeTabs[index].activeAgentSessionID != identity.sessionID
        else { return nil }
        return (canonical.composeTabs[index], index)
    }

    private static func reconcilingCanonicalAdmissionSuccessor(
        in local: WorkspaceModel,
        canonical: WorkspaceModel,
        identity: AgentProvisionalAdmissionIdentity
    ) -> WorkspaceModel? {
        guard local.id == identity.workspaceID,
              canonical.id == identity.workspaceID,
              let successor = canonicalAdmissionSuccessor(in: canonical, identity: identity)
        else { return nil }

        var reconciled = local
        reconciled.composeTabs.removeAll {
            $0.id == identity.tabID || $0.activeAgentSessionID == identity.sessionID
        }
        reconciled.stashedTabs.removeAll {
            $0.tab.id == identity.tabID || $0.tab.activeAgentSessionID == identity.sessionID
        }
        reconciled.composeTabs.insert(
            successor.tab,
            at: min(successor.index, reconciled.composeTabs.count)
        )
        if canonical.activeComposeTabID == identity.tabID {
            reconciled.activeComposeTabID = identity.tabID
        } else if !reconciled.composeTabs.contains(where: {
            $0.id == reconciled.activeComposeTabID
        }) {
            reconciled.activeComposeTabID = canonical.activeComposeTabID.flatMap { canonicalActiveID in
                reconciled.composeTabs.contains(where: { $0.id == canonicalActiveID })
                    ? canonicalActiveID
                    : nil
            } ?? reconciled.composeTabs.first?.id
        }
        return reconciled
    }

    private func terminalRecoveryOutcomeForCanonicalConflict(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation: AgentAdmissionRecoveryMutation,
        removal: InMemoryAdmissionRemoval?,
        canonical: WorkspaceModel,
        snapshot: DomainWorkspaceSnapshot
    ) -> AgentAdmissionRecoveryOutcome {
        guard Self.canonicalAdmissionSuccessor(in: canonical, identity: identity) != nil else {
            return .ownershipChanged
        }
        guard reconcileCanonicalAdmissionSuccessor(
            identity,
            mutation: mutation,
            removal: removal,
            canonical: canonical,
            snapshot: snapshot
        ) else {
            return .failed(.durabilityUncertain)
        }
        return .ownershipChanged
    }

    /// A durable successor owns the contested identity. Reconcile every local presentation while
    /// recovery still suppresses ordinary writers so a stale removal cannot be published afterward.
    private func reconcileCanonicalAdmissionSuccessor(
        _ identity: AgentProvisionalAdmissionIdentity,
        mutation _: AgentAdmissionRecoveryMutation,
        removal: InMemoryAdmissionRemoval?,
        canonical: WorkspaceModel,
        snapshot: DomainWorkspaceSnapshot
    ) -> Bool {
        let index = removal?.workspaceIndex ?? workspaceIndex(for: identity.workspaceID)
        guard let index,
              workspaces.indices.contains(index),
              workspaces[index].id == identity.workspaceID
        else { return false }

        let stateVersionUnchanged = removal.map {
            stateVersionByWorkspaceID[identity.workspaceID, default: 0] == $0.stateVersion
        } == true
        let managerProjection: WorkspaceModel
        let localMatchesCanonical: Bool
        if stateVersionUnchanged {
            let reconciled = reconcilingDraftsAfterAdmission(
                in: canonical, from: workspaces[index], excluding: identity.tabID
            )
            managerProjection = reconciled
            localMatchesCanonical = reconciled == canonical
        } else {
            guard let merged = Self.reconcilingCanonicalAdmissionSuccessor(
                in: workspaces[index],
                canonical: canonical,
                identity: identity
            ) else { return false }
            managerProjection = merged
            localMatchesCanonical = false
        }

        var promptProjection: WorkspaceModel?
        if activeWorkspaceID == identity.workspaceID {
            var live = workspaces[index]
            live.composeTabs = promptViewModel.currentComposeTabs
            live.stashedTabs = promptViewModel.currentStashedTabs
            live.activeComposeTabID = promptViewModel.activeComposeTabID
            promptProjection = Self.reconcilingCanonicalAdmissionSuccessor(
                in: live,
                canonical: canonical,
                identity: identity
            )
            guard promptProjection != nil else { return false }
        }

        workspaces[index] = managerProjection
        if let promptProjection {
            promptViewModel.loadComposeTabsFromWorkspace(promptProjection)
        }
        applyDomainAuthorityBaseline(
            workspaceID: identity.workspaceID,
            revisions: snapshot.revisions,
            digest: snapshot.document.contentDigest,
            health: snapshot.health,
            catalogRevision: domainWorkspaceCatalogRevision
        )
        if stateVersionUnchanged {
            invalidateFullDocumentAdoption(workspaceID: identity.workspaceID)
            adoptFullDocumentBaseline(
                workspaceID: identity.workspaceID,
                revisions: snapshot.revisions,
                digest: snapshot.document.contentDigest,
                fileURL: snapshot.document.fileURL
            )
        }
        if localMatchesCanonical,
           snapshot.revisions.dirtyRevision == nil,
           let removal
        {
            lastSavedVersionByWorkspaceID[identity.workspaceID] = removal.stateVersion
            markLocalModelMatchesSavedCanonical(workspaceID: identity.workspaceID)
        }
        WorkspaceFileDecodeCache.shared.invalidate(url: snapshot.document.fileURL)
        return true
    }

    private func recoverLegacyProvisionalAgentAdmission(
        _ key: AgentAdmissionRecoveryKey
    ) async -> AgentAdmissionRecoveryOutcome {
        let identity = key.identity
        let mutation = key.mutation
        guard let workspace = workspace(withID: identity.workspaceID) else {
            return .failed(.workspaceChanged)
        }
        let fileURL = workspaceFileURL(for: workspace)
        await workspaceDiskWriter.flush(url: fileURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .failed(.durabilityUncertain)
        }
        let persisted: WorkspaceModel
        do {
            guard let loaded = try Self.loadPersistedWorkspaceFromFile(
                at: fileURL,
                scheduleNormalizationWriteback: false
            ) else { return .failed(.unrecoverableDocument) }
            persisted = loaded
        } catch {
            return .failed(.unrecoverableDocument)
        }
        switch WorkspaceAgentAdmissionDocument.recoveryProjection(
            in: persisted,
            identity: identity,
            mutation: mutation
        ) {
        case .conflict:
            return .ownershipChanged
        case .absent:
            guard removeProvisionalAdmissionFromMemory(identity, mutation: mutation) != nil else {
                return .ownershipChanged
            }
            return .alreadyRecovered(revision: nil, digest: nil)
        case let .removed(recoveredPersisted):
            let data: Data
            do {
                data = try JSONEncoder().encode(recoveredPersisted)
            } catch {
                return .failed(.persistenceFailure)
            }
            guard let removalBeforeWrite = prepareProvisionalAdmissionRemovalFromMemory(
                identity,
                mutation: mutation
            ) else {
                return .ownershipChanged
            }
            await drainWorkingCommitsForAdmissionRecovery(workspaceID: identity.workspaceID)
            WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
            await workspaceDiskWriter.enqueueAndWait(data: data, url: fileURL)
            await workspaceDiskWriter.flush(url: fileURL)
            WorkspaceFileDecodeCache.shared.invalidate(url: fileURL)
            let verified: WorkspaceModel
            do {
                guard let loaded = try Self.loadPersistedWorkspaceFromFile(
                    at: fileURL,
                    scheduleNormalizationWriteback: false
                ) else { return .failed(.durabilityUncertain) }
                verified = loaded
            } catch {
                return .failed(.durabilityUncertain)
            }
            guard verified.id == identity.workspaceID,
                  verified == recoveredPersisted,
                  case .absent = WorkspaceAgentAdmissionDocument.recoveryProjection(
                      in: verified,
                      identity: identity,
                      mutation: mutation
                  )
            else { return .failed(.durabilityUncertain) }
            guard let currentRemoval = prepareProvisionalAdmissionRemovalFromMemory(
                identity,
                mutation: mutation
            ) else {
                return .failed(.durabilityUncertain)
            }
            if stateVersionByWorkspaceID[identity.workspaceID, default: 0] == removalBeforeWrite.stateVersion,
               workspaces.indices.contains(currentRemoval.workspaceIndex),
               workspaces[currentRemoval.workspaceIndex].id == identity.workspaceID
            {
                let reconciled = reconcilingDraftsAfterAdmission(
                    in: verified, from: workspaces[currentRemoval.workspaceIndex], excluding: identity.tabID
                )
                workspaces[currentRemoval.workspaceIndex] = reconciled
                if let promptMutation = currentRemoval.promptMutation {
                    switch promptMutation {
                    case let .remove(promptRemoval):
                        promptViewModel.applyProvisionalAgentAdmissionProjectionRemoval(promptRemoval)
                    case let .replace(workspace):
                        promptViewModel.loadComposeTabsFromWorkspace(workspace)
                    }
                }
                if reconciled == verified {
                    lastSavedVersionByWorkspaceID[identity.workspaceID] = removalBeforeWrite.stateVersion
                    markLocalModelMatchesSavedCanonical(workspaceID: identity.workspaceID)
                }
            } else if applyProvisionalAdmissionRemovalFromMemory(
                currentRemoval,
                identity: identity
            ) == nil {
                return .failed(.durabilityUncertain)
            }
            return .recovered(revision: nil, digest: nil)
        }
    }

    static let agentAdmissionCanonicalOwnershipKey = WorkspaceAgentAdmissionReadiness.agentAdmissionCanonicalOwnershipKey
    static let agentAdmissionConvergenceFailureCategoryKey = WorkspaceAgentAdmissionReadiness.agentAdmissionConvergenceFailureCategoryKey
    /// Prove ownership of the dirty canonical revision, finish that save with one revision-pinned
    /// fail-closed command, then return a fresh admission read.
    private func resolveDirtyCanonicalForAgentAdmission(
        workspaceID: UUID,
        client: DomainWorkspaceAuthorityClient
    ) async -> (ownership: WorkspaceAgentAdmissionReadiness.DirtyOwnership?, refreshed: DomainWorkspaceAdmissionSnapshot?) {
        // Like an explicit save, this supersedes a queued capture: a delayed working commit must not
        // land between the ownership proof and the pinned save. The capture stays unsaved locally
        // and is persisted by the next ordinary save.
        var awaitedPendingCommit = false
        if let pending = domainWorkingCommitTasks.removeValue(forKey: workspaceID) {
            pending.cancel()
            await pending.value
            awaitedPendingCommit = true
        }
        guard let current = await client.canonicalWorkspaceSnapshot(workspaceID),
              current.health.acceptsMutations
        else { return await (nil, client.agentAdmissionSnapshot(workspaceID)) }
        guard current.revisions.dirtyRevision != nil else {
            return await (nil, client.agentAdmissionSnapshot(workspaceID))
        }
        guard let provenance = ownedCanonicalWorkingProvenance(current, workspaceID: workspaceID) else {
            if ownWorkingCommitProvenanceByWorkspaceID[workspaceID] != nil {
                forgetSupersededOwnWorkingPublication(workspaceID: workspaceID)
            }
            if let resolution = await saveAgentToolWorkingStateForAdmission(workspaceID: workspaceID, client: client) {
                return resolution
            }
            recordOwnedWorkingConvergence(
                "notOwned",
                workspaceID: workspaceID,
                source: .agentAdmissionOwnedWorkingConvergence
            )
            // Evidence must describe the state this decision saw, which a landed commit changed.
            return await (
                .notOwnedByWindow,
                awaitedPendingCommit ? client.agentAdmissionSnapshot(workspaceID) : nil
            )
        }
        let result = await convergeOwnedWorkingPublication(
            workspaceID: workspaceID,
            provenance: provenance,
            fileURL: current.document.fileURL,
            source: .agentAdmissionOwnedWorkingConvergence
        )
        let refreshed = await client.agentAdmissionSnapshot(workspaceID)
        switch result {
        case .converged:
            // A write that landed after the pinned save is not this window's to converge.
            guard refreshed.snapshot?.revisions.dirtyRevision != nil else { return (nil, refreshed) }
            return await saveAgentToolWorkingStateForAdmission(workspaceID: workspaceID, client: client)
                ?? (.notOwnedByWindow, refreshed)
        case let .failed(category):
            return (.ownedConvergenceFailed(category), refreshed)
        }
    }

    /// Saves state written only by agent tools, then returns a fresh admission read. Attempts are
    /// bounded but not single, because a running agent can commit another read in between. Nil
    /// when another writer's change is unsaved too; that state stays fail-closed.
    private func saveAgentToolWorkingStateForAdmission(
        workspaceID: UUID,
        client: DomainWorkspaceAuthorityClient
    ) async -> (ownership: WorkspaceAgentAdmissionReadiness.DirtyOwnership?, refreshed: DomainWorkspaceAdmissionSnapshot?)? {
        var refreshed: DomainWorkspaceAdmissionSnapshot?
        for _ in 0 ..< 4 {
            var failure: WorkspacePersistenceFailureCategory?
            switch await saveAgentToolWorkingState(workspaceID: workspaceID, source: .agentAdmissionOwnedWorkingConvergence) {
            case .notApplicable:
                guard refreshed != nil else { return nil }
                return await (.notOwnedByWindow, client.agentAdmissionSnapshot(workspaceID))
            case .saved:
                break
            case let .failed(category):
                failure = category
            }
            let latest = await client.agentAdmissionSnapshot(workspaceID)
            refreshed = latest
            guard latest.snapshot?.revisions.dirtyRevision != nil else { return (nil, latest) }
            if let failure, failure != .authorityRevisionConflict { return (.agentToolSaveFailed(failure), latest) }
        }
        return (.agentToolSaveFailed(.authorityRevisionConflict), refreshed)
    }

    private func refreshCanonicalWorkspaceForAgentAdmission(
        workspaceID: UUID,
        timing: WorkspaceAgentAdmissionTiming? = nil
    ) async throws {
        guard let initialWorkspace = workspace(withID: workspaceID) else {
            throw NSError(
                domain: "RepoPrompt.AgentAdmission",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The target workspace disappeared before Agent admission."]
            )
        }
        guard !initialWorkspace.isEphemeral, let domainWorkspaceAuthorityClient else { return }
        timing?.begin(.refresh)
        defer { timing?.end() }
        let initial: WorkspaceAgentAdmissionReadiness.Sample
        #if DEBUG
            if let agentAdmissionCanonicalSnapshotHandlerForTesting {
                initial = await .init(snapshot: agentAdmissionCanonicalSnapshotHandlerForTesting(workspaceID))
            } else {
                initial = await .init(domainWorkspaceAuthorityClient.agentAdmissionSnapshot(workspaceID))
            }
        #else
            initial = await .init(domainWorkspaceAuthorityClient.agentAdmissionSnapshot(workspaceID))
        #endif
        let snapshot = try await WorkspaceAgentAdmissionReadiness.requireClean(
            initial: initial,
            refresh: { await domainWorkspaceAuthorityClient.agentAdmissionSnapshot(workspaceID) },
            awaitOwnedSave: {
                let ownSaves = self.ownTrackedSaveTasks(workspaceID: workspaceID)
                guard !ownSaves.isEmpty else { return false }
                timing?.begin(.save)
                defer { timing?.end() }
                #if DEBUG
                    self.agentAdmissionWillAwaitOwnSavesHandlerForTesting?(workspaceID, ownSaves.count)
                #endif
                for task in ownSaves {
                    try await Self.awaitOwnSaveCompletion(task)
                }
                return true
            },
            finishOwnedWorkingSave: {
                await self.resolveDirtyCanonicalForAgentAdmission(workspaceID: workspaceID, client: domainWorkspaceAuthorityClient)
            },
            timing: timing
        )
        let canonicalIdentityEnvelope = try JSONDecoder().decode(
            WorkspaceTabIdentityEnvelope.self,
            from: snapshot.document.documentBytes
        )
        var canonicalTabIDs = Set<UUID>()
        for tabID in canonicalIdentityEnvelope.composeTabs.map(\.id)
            + canonicalIdentityEnvelope.stashedTabs.map(\.tab.id)
        {
            guard canonicalTabIDs.insert(tabID).inserted else {
                throw AgentAdmissionCanonicalRefreshError.duplicateTabID(tabID)
            }
        }
        let canonical = try Self.decodeDomainWorkspaceProjection(snapshot.document)
        guard canonical.id == workspaceID else {
            throw NSError(
                domain: "RepoPrompt.AgentAdmission",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Canonical workspace identity changed before Agent admission."]
            )
        }

        guard let currentIndex = workspaceIndex(for: workspaceID) else {
            throw NSError(
                domain: "RepoPrompt.AgentAdmission",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The target workspace disappeared before Agent admission."]
            )
        }
        let currentWorkspace = workspaces[currentIndex]
        let refreshedWorkspace = try Self.refreshingAgentSessionIdentities(in: currentWorkspace, from: canonical)
        if refreshedWorkspace != currentWorkspace {
            var projected = workspaces
            projected[currentIndex] = refreshedWorkspace
            let lifecycleProjection = agentSessionProjectionReconciler?(
                projected,
                workspaces,
                [workspaceID: .working(revision: snapshot.revisions.workingRevision, digest: snapshot.document.contentDigest)]
            )
            projected = lifecycleProjection?.workspaces ?? projected
            applyVisibleComposeTabSelection(to: &projected)
            workspaces = projected
            if let protectedWorkspaceIDs = lifecycleProjection?.newlyRequiredRepairWorkspaceIDs {
                for protectedWorkspaceID in protectedWorkspaceIDs {
                    bumpStateVersion(for: protectedWorkspaceID)
                }
            }
            if activeWorkspaceID == workspaceID,
               let refreshed = workspace(withID: workspaceID)
            {
                promptViewModel.refreshComposeTabsFromWorkspace(refreshed)
            }
            presentAdoptedHostContextCommits(lifecycleProjection?.adoptedHostContextTabs ?? [:])
            WorkspaceFileDecodeCache.shared.invalidate(url: snapshot.document.fileURL)
        }

        domainWorkspaceFileURLsByID[workspaceID] = snapshot.document.fileURL
        applyDomainAuthorityBaseline(
            workspaceID: workspaceID,
            revisions: snapshot.revisions,
            digest: snapshot.document.contentDigest,
            health: snapshot.health,
            catalogRevision: domainWorkspaceCatalogRevision
        )
    }

    private static func refreshingAgentSessionIdentities(
        in local: WorkspaceModel,
        from canonical: WorkspaceModel
    ) throws -> WorkspaceModel {
        let canonicalTabs = canonical.composeTabs + canonical.stashedTabs.map(\.tab)
        var canonicalTabsByID: [UUID: ComposeTabState] = [:]
        for tab in canonicalTabs {
            guard canonicalTabsByID.updateValue(tab, forKey: tab.id) == nil else {
                throw AgentAdmissionCanonicalRefreshError.duplicateTabID(tab.id)
            }
        }

        let canonicalComposeTabIDs = Set(canonical.composeTabs.map(\.id))
        let canonicalStashedTabIDs = Set(canonical.stashedTabs.map(\.tab.id))
        let localTabs = local.composeTabs + local.stashedTabs.map(\.tab)
        let localTabsByID = Dictionary(localTabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var refreshed = local
        refreshed.composeTabs = local.composeTabs.compactMap { localTab in
            guard let canonicalTab = canonicalTabsByID[localTab.id] else {
                return localTab.activeAgentSessionID == nil ? localTab : nil
            }
            guard canonicalComposeTabIDs.contains(localTab.id) else { return nil }
            var merged = localTab
            merged.activeAgentSessionID = canonicalTab.activeAgentSessionID
            return merged
        }
        var refreshedComposeTabIDs = Set(refreshed.composeTabs.map(\.id))
        for canonicalTab in canonical.composeTabs where refreshedComposeTabIDs.insert(canonicalTab.id).inserted {
            var merged = localTabsByID[canonicalTab.id] ?? canonicalTab
            merged.activeAgentSessionID = canonicalTab.activeAgentSessionID
            refreshed.composeTabs.append(merged)
        }

        refreshed.stashedTabs = local.stashedTabs.compactMap { localStashed in
            guard let canonicalTab = canonicalTabsByID[localStashed.tab.id] else {
                return localStashed.tab.activeAgentSessionID == nil ? localStashed : nil
            }
            guard canonicalStashedTabIDs.contains(localStashed.tab.id) else { return nil }
            var merged = localStashed
            merged.tab.activeAgentSessionID = canonicalTab.activeAgentSessionID
            return merged
        }
        var refreshedStashedTabIDs = Set(refreshed.stashedTabs.map(\.tab.id))
        for canonicalStashed in canonical.stashedTabs
            where refreshedStashedTabIDs.insert(canonicalStashed.tab.id).inserted
        {
            var merged = canonicalStashed
            if let localTab = localTabsByID[canonicalStashed.tab.id] {
                merged.tab = localTab
                merged.tab.activeAgentSessionID = canonicalStashed.tab.activeAgentSessionID
            }
            refreshed.stashedTabs.append(merged)
        }

        let refreshedTabIDs = refreshed.composeTabs.map(\.id) + refreshed.stashedTabs.map(\.tab.id)
        if let duplicateID = Dictionary(grouping: refreshedTabIDs, by: { $0 })
            .first(where: { $0.value.count > 1 })?.key
        {
            throw AgentAdmissionCanonicalRefreshError.duplicateTabID(duplicateID)
        }
        refreshed.activeComposeTabID = canonical.activeComposeTabID
        let selection = local.activeComposeTabID.map { WorkspaceComposeTabSelection(workspaceID: local.id, tabID: $0) }
        refreshed.activeComposeTabID = WorkspaceComposeTabSelection.resolve(in: refreshed, preserving: selection)
        return refreshed
    }

    /// Must run inside the admission lease, before a new provisional binding is installed.
    /// Identity-only refresh can observe a newer digest without adopting its complete document.
    /// Join the existing projection owner to obtain that witness instead of rebasing stale bytes.
    func prepareAgentAdmissionWriteBaseline(
        workspaceID: UUID,
        timing: WorkspaceAgentAdmissionTiming? = nil
    ) async throws -> WorkspacePersistenceOutcome? {
        guard let workspace = workspace(withID: workspaceID), !workspace.isEphemeral,
              domainWorkspaceAuthorityClient != nil
        else { return nil }
        if fullDocumentWriteBaseline(workspaceID: workspaceID) != nil { return nil }
        let didRefresh: Bool
        if let refresh = domainCatalogRefreshAwaiter {
            timing?.begin(.catalogRefresh)
            didRefresh = await refresh()
            timing?.end()
        } else {
            didRefresh = false
        }
        guard didRefresh else {
            try Task.checkCancellation()
            return .rejected(
                reason: "workspace_save_failed", category: .workspaceChanged,
                domainDiagnostic: "agent_admission_document_adoption_unavailable"
            )
        }
        try Task.checkCancellation()
        try await refreshCanonicalWorkspaceForAgentAdmission(workspaceID: workspaceID, timing: timing)
        guard !isPreparingForWindowClose, activeWorkspaceID == workspaceID,
              fullDocumentWriteBaseline(workspaceID: workspaceID) != nil
        else {
            return .rejected(
                reason: "workspace_save_failed", category: .workspaceChanged,
                domainDiagnostic: "agent_admission_document_adoption_changed"
            )
        }
        return nil
    }

    func makeAgentAdmissionTiming() -> WorkspaceAgentAdmissionTiming {
        #if DEBUG
            if let factory = agentAdmissionTimingFactoryForTesting { return factory() }
        #endif
        return WorkspaceAgentAdmissionTiming()
    }

    func withAgentSessionAdmission<T>(
        workspaceID: UUID,
        admissionID: UUID,
        refreshCanonicalState: Bool = false,
        kind: WorkspaceAgentAdmissionTiming.Kind,
        classifyOutcome: @MainActor (T) -> WorkspaceAgentAdmissionTiming.Outcome = { _ in .committed },
        classifyError: @MainActor (Error) -> WorkspaceAgentAdmissionTiming.Outcome = { _ in .threw },
        timing injectedTiming: WorkspaceAgentAdmissionTiming? = nil,
        operation: @MainActor () async throws -> T
    ) async throws -> T {
        let timing = injectedTiming ?? makeAgentAdmissionTiming()
        return try await workspaceAgentAdmissionCoordinator.withAdmission(
            workspaceID: workspaceID, admissionID: admissionID, kind: kind,
            classifyOutcome: classifyOutcome, classifyError: classifyError, timing: timing,
            prepare: {
                if refreshCanonicalState {
                    try await self.refreshCanonicalWorkspaceForAgentAdmission(workspaceID: workspaceID, timing: timing)
                }
            }, operation: operation
        )
    }

    func reserveProvisionalAgentSession(
        workspaceID: UUID,
        sessionID: UUID,
        ownerID: UUID
    ) -> Bool {
        workspaceAgentAdmissionCoordinator.reserveProvisionalSession(
            workspaceID: workspaceID,
            sessionID: sessionID,
            ownerID: ownerID
        )
    }

    func releaseProvisionalAgentSession(
        workspaceID: UUID,
        sessionID: UUID,
        ownerID: UUID
    ) {
        workspaceAgentAdmissionCoordinator.releaseProvisionalSession(
            workspaceID: workspaceID,
            sessionID: sessionID,
            ownerID: ownerID
        )
    }

    func hasActiveProvisionalAgentSession(
        workspaceID: UUID,
        sessionID: UUID
    ) -> Bool {
        workspaceAgentAdmissionCoordinator.hasActiveProvisionalSession(
            workspaceID: workspaceID,
            sessionID: sessionID
        )
    }

    func retainProvisionalAgentAdmissionRecovery(
        recoveryID: UUID,
        workspaceID: UUID,
        sessionID: UUID,
        reservationOwnerID: UUID,
        start: AgentAdmissionRetainedRecoveryStart = .automatic,
        operation: @escaping @MainActor @Sendable () async -> AgentAdmissionRetainedRecoverySettlement
    ) {
        workspaceAgentAdmissionCoordinator.retainRecovery(
            recoveryID: recoveryID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            reservationOwnerID: reservationOwnerID,
            start: start,
            operation: operation
        )
    }

    func retryRetainedProvisionalAgentAdmissionRecovery(
        recoveryID: UUID
    ) async -> AgentAdmissionRetainedRecoverySettlement? {
        await workspaceAgentAdmissionCoordinator.retryRetainedRecovery(recoveryID: recoveryID)
    }

    func retainedProvisionalAgentAdmissionRecoveryState(
        recoveryID: UUID
    ) -> AgentAdmissionRetainedRecoveryState? {
        workspaceAgentAdmissionCoordinator.retainedRecoveryState(recoveryID: recoveryID)
    }

    func retainedProvisionalAgentAdmissionRecoveryIDs(
        for workspaceID: UUID
    ) -> [UUID] {
        workspaceAgentAdmissionCoordinator.retainedRecoveryIDs(for: workspaceID)
    }

    func recordAgentAdmissionRecoveryBlocked(
        _ identity: AgentProvisionalAdmissionIdentity,
        category: WorkspacePersistenceFailureCategory,
        attempts: Int
    ) {
        let fields = [
            "event=agentAdmission.recovery.blockedManual",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(identity.workspaceID))",
            "recovery=\(WorkspaceAgentAdmissionCoordinator.redactedID(identity.recoveryID))",
            "session=\(WorkspaceAgentAdmissionCoordinator.redactedID(identity.sessionID))",
            "category=\(Self.sanitizedAdmissionDiagnostic(category.rawValue))",
            "attempts=\(attempts)"
        ].joined(separator: " ")
        Self.agentAdmissionLogger.notice("\(fields, privacy: .public)")
    }

    func recordAgentAdmissionSaveFailure(
        _ failure: WorkspacePersistenceFailure,
        workspaceID: UUID,
        source: WorkspaceSaveSource
    ) {
        guard source.description.hasPrefix("agentSessionLifecycle") else { return }
        let event = switch failure.category {
        case .localSavePreparationRetryExhausted:
            "localRetryExhausted"
        case .authorityRevisionConflict, .authorityExternalConflict:
            "authorityConflict"
        case .durabilityUncertain:
            "durabilityUncertain"
        default:
            "rejected"
        }
        let fields = [
            "event=workspaceSave.agentAdmission.\(event)",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))",
            "source=\(Self.sanitizedAdmissionDiagnostic(source.description))",
            "category=\(failure.category.rawValue)",
            "domainError=\(failure.domainErrorCode?.rawValue ?? "nil")",
            "authorityStarted=\(failure.authorityStarted)",
            "acceptedOutcomeApplied=\(failure.acceptedOutcomeApplied)"
        ].joined(separator: " ")
        Self.agentAdmissionLogger.notice("\(fields, privacy: .public)")
    }

    func recordAgentAdmissionSaveSuccess(
        workspaceID: UUID,
        stateVersion: Int,
        source: WorkspaceSaveSource
    ) {
        guard source.description.hasPrefix("agentSessionLifecycle") else { return }
        let fields = [
            "event=workspaceSave.agentAdmission.persisted",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))",
            "source=\(Self.sanitizedAdmissionDiagnostic(source.description))",
            "stateVersion=\(stateVersion)"
        ].joined(separator: " ")
        Self.agentAdmissionLogger.notice("\(fields, privacy: .public)")
    }

    func recordAgentAdmissionLocalRetry(
        workspaceID: UUID,
        capturedStateVersion: Int,
        latestStateVersion: Int,
        remainingRetryCount: Int,
        source: WorkspaceSaveSource
    ) {
        guard source.description.hasPrefix("agentSessionLifecycle") else { return }
        let fields = [
            "event=workspaceSave.agentAdmission.localRetry",
            "workspace=\(WorkspaceAgentAdmissionCoordinator.redactedID(workspaceID))",
            "source=\(Self.sanitizedAdmissionDiagnostic(source.description))",
            "capturedStateVersion=\(capturedStateVersion)",
            "latestStateVersion=\(latestStateVersion)",
            "remainingRetryCount=\(remainingRetryCount)"
        ].joined(separator: " ")
        Self.agentAdmissionLogger.notice("\(fields, privacy: .public)")
    }
}
