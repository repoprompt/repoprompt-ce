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
    #if DEBUG
        /// Joins scheduled saves before an isolated fixture tears down its authority/storage.
        func debugDrainScheduledSaves() async {
            while !scheduledWorkspaceSaveTasks.isEmpty {
                let tasks = scheduledWorkspaceSaveTasks.values.flatMap(\.values)
                for task in tasks {
                    await task.value
                }
            }
        }

        /// Cancels a workspace's scheduled saves the way window close and recovery drains do,
        /// leaving any already-published working document without a successor save. With
        /// `join: false` the tasks stay tracked so `debugDrainScheduledSaves` can join them after a
        /// test releases a gate the cancelled save is suspended on.
        @discardableResult
        func debugCancelScheduledSaves(workspaceID: UUID, join: Bool = true) async -> Int {
            guard let scheduled = scheduledWorkspaceSaveTasks[workspaceID] else { return 0 }
            scheduled.values.forEach { $0.cancel() }
            guard join else { return scheduled.count }
            scheduledWorkspaceSaveTasks.removeValue(forKey: workspaceID)
            for task in scheduled.values {
                await task.value
            }
            return scheduled.count
        }

        func debugPerformPollTimerSave() async {
            await performPollTimerSave()
        }

        func debugOwnWorkingCommitRevision(_ workspaceID: UUID) -> UInt64? {
            ownWorkingCommitProvenanceByWorkspaceID[workspaceID]?.workingRevision
        }
    #endif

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

    #if DEBUG
        func setWorkspaceSaveConflictHandlerForTesting(_ handler: (([String: String]) -> Void)?) {
            workspaceSaveConflictHandlerForTesting = handler
        }
    #endif

    /// Returns the registration token a scoped read must register with, or `nil` when the last
    /// confirmed registration already covers the workspace's current dirty-tracking state version
    /// and file URL (the common case for consecutive reads). An outstanding attempt for the same
    /// state is reused so retries after a failed registration stay idempotent.
    func domainReadRegistrationToken(
        for workspace: WorkspaceModel,
        fileURL: URL
    ) -> DomainReadRegistrationToken? {
        let stateVersion = stateVersionByWorkspaceID[workspace.id, default: 0]
        if let confirmed = confirmedDomainReadRegistrationsByWorkspaceID[workspace.id],
           confirmed.stateVersion == stateVersion,
           confirmed.fileURL == fileURL
        {
            return nil
        }
        if let pending = pendingDomainReadRegistrationsByWorkspaceID[workspace.id],
           pending.stateVersion == stateVersion,
           pending.fileURL == fileURL
        {
            return pending
        }
        nextDomainReadRegistrationAttemptID &+= 1
        let token = DomainReadRegistrationToken(
            workspaceID: workspace.id,
            stateVersion: stateVersion,
            attemptID: nextDomainReadRegistrationAttemptID,
            fileURL: fileURL
        )
        pendingDomainReadRegistrationsByWorkspaceID[workspace.id] = token
        return token
    }

    /// Confirms a successful awaited `registerForRead` for `token`. Confirmation requires the
    /// workspace's current dirty-tracking state version, current file URL, and exact pending
    /// attempt to still match: a state-version bump or a projection-driven invalidation that raced
    /// the awaited registration keeps the cache unconfirmed so the next scoped read re-registers.
    func confirmDomainReadRegistration(_ token: DomainReadRegistrationToken) {
        guard stateVersionByWorkspaceID[token.workspaceID, default: 0] == token.stateVersion,
              let workspace = workspace(withID: token.workspaceID),
              workspaceFileURL(for: workspace) == token.fileURL,
              pendingDomainReadRegistrationsByWorkspaceID[token.workspaceID] == token
        else { return }
        pendingDomainReadRegistrationsByWorkspaceID.removeValue(forKey: token.workspaceID)
        confirmedDomainReadRegistrationsByWorkspaceID[token.workspaceID] = token
    }

    /// Drops confirmed and pending read registrations whose workspace was removed, became
    /// unavailable, or whose projected digest moved. Retained presentation metadata is not proof
    /// that the authority still holds a read overlay for the window's last-known model.
    func invalidateConfirmedDomainReadRegistrations(
        previousDigestsByWorkspaceID: [UUID: String],
        projectedDigestsByWorkspaceID: [UUID: String]
    ) {
        for workspaceID in previousDigestsByWorkspaceID.keys
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        for (workspaceID, projected) in projectedDigestsByWorkspaceID
            where previousDigestsByWorkspaceID[workspaceID] != projected
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        // Defensive: tracked workspaces absent from the projected digest map cannot be validated.
        for workspaceID in Array(confirmedDomainReadRegistrationsByWorkspaceID.keys)
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
        for workspaceID in Array(pendingDomainReadRegistrationsByWorkspaceID.keys)
            where projectedDigestsByWorkspaceID[workspaceID] == nil
        {
            invalidateDomainReadRegistration(for: workspaceID)
        }
    }

    /// Removes one workspace's confirmed registration and outstanding pending attempt so an
    /// in-flight registration token issued before this point cannot be confirmed afterward.
    /// Both removals are complete: an invalidated or removed workspace retains no registration
    /// state at all.
    func invalidateDomainReadRegistration(for workspaceID: UUID) {
        confirmedDomainReadRegistrationsByWorkspaceID.removeValue(forKey: workspaceID)
        pendingDomainReadRegistrationsByWorkspaceID.removeValue(forKey: workspaceID)
    }

    #if DEBUG
        func debugDomainReadRegistrationStateExistsForWorkspace(_ workspaceID: UUID) -> Bool {
            confirmedDomainReadRegistrationsByWorkspaceID[workspaceID] != nil
                || pendingDomainReadRegistrationsByWorkspaceID[workspaceID] != nil
        }
    #endif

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

    #if DEBUG
        struct ApplyEditsRebaseProbeSelectionSnapshot: Equatable {
            let workspaceID: UUID
            let tabID: UUID
            let selectionRevision: UInt64
            let ranges: [LineRange]
        }

        func debugStateVersionForWorkspace(_ workspaceID: UUID) -> Int {
            stateVersionByWorkspaceID[workspaceID, default: 0]
        }

        func debugLastSavedVersionForWorkspace(_ workspaceID: UUID) -> Int? {
            lastSavedVersionByWorkspaceID[workspaceID]
        }

        /// True while an own capture or own working commit is not known to be covered by a save.
        func debugHasUnsavedWorkingPublication(_ workspaceID: UUID) -> Bool {
            needsOwnWorkingPublicationResolution(workspaceID: workspaceID)
        }

        /// Reproduces a save capture whose save never completes (cancelled scheduled save or an
        /// early-returning refresh): capture/publish the working document, settle it, no save.
        func debugCaptureActiveWorkspaceWithoutSave(_ workspaceID: UUID) async {
            guard let index = workspaceIndex(for: workspaceID) else { return }
            captureActiveTabSnapshotForWorkspaceIndex(index)
            await debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspaceID)
        }

        func debugRepoPathBaselineForWorkspace(_ workspaceID: UUID) -> [String]? {
            lastSyncedRepoPathsByWorkspaceID[workspaceID]
        }

        func debugDomainAuthorityBaseline(
            for workspaceID: UUID
        ) -> (revisions: DomainRevisionState?, digest: String?, health: DomainAuthorityHealth?) {
            (
                domainWorkspaceRevisionsByID[workspaceID],
                domainWorkspaceDigestsByID[workspaceID],
                domainWorkspaceHealthByID[workspaceID]
            )
        }

        func debugAgentAdmissionRecoveryOwns(
            _ identity: AgentProvisionalAdmissionIdentity
        ) -> Bool {
            agentAdmissionRecoveryOwners.contains(identity)
        }

        func debugPublishWorkingDocumentToDomainAuthority(_ workspace: WorkspaceModel) async {
            publishWorkingDocumentToDomainAuthority(workspace)
            await debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: workspace.id)
        }

        func debugAwaitWorkingDocumentCommitToDomainAuthority(workspaceID: UUID) async {
            await domainWorkingCommitTasks[workspaceID]?.value
        }

        func cancelNextWorkingCommitAfterAuthorityOutcomeForTesting(workspaceID: UUID) {
            cancelWorkingCommitAfterOutcomeWorkspaceIDsForTesting.insert(workspaceID)
        }

        func setWorkspaceSavePreparationDidFinishHandlerForTesting(
            _ handler: (@Sendable (UUID, URL, Int) async -> Void)?
        ) {
            workspaceSavePreparationDidFinishHandlerForTesting = handler
        }

        func setComposeTabFastStateDidApplyHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            composeTabFastStateDidApplyHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryWorkingCommitHandlerForTesting(
            _ handler: (@MainActor (UUID, AgentAdmissionRecoveryWorkingCommit) async -> Bool)?
        ) {
            agentAdmissionRecoveryWorkingCommitHandlerForTesting = handler
        }

        func setAgentAdmissionRecoverySaveResponseHandlerForTesting(
            _ handler: (@MainActor (UUID, DomainCommandOutcome) async -> Bool)?
        ) {
            agentAdmissionRecoverySaveResponseHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryDidCoalesceHandlerForTesting(
            _ handler: (@MainActor (AgentProvisionalAdmissionIdentity) async -> Void)?
        ) {
            agentAdmissionRecoveryDidCoalesceHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryReplacementPreparationHandlerForTesting(
            _ handler: (@MainActor (UUID) -> Bool)?
        ) {
            agentAdmissionRecoveryReplacementPreparationHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryReplacementResponseHandlerForTesting(
            _ handler: (@MainActor (UUID, DomainCommandOutcome) async -> Bool)?
        ) {
            agentAdmissionRecoveryReplacementResponseHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryReplacementDispatchHandlerForTesting(
            _ handler: (@MainActor (UUID, UInt64) async -> DomainCommandOutcome?)?
        ) {
            agentAdmissionRecoveryReplacementDispatchHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Bool)?
        ) {
            agentAdmissionRecoveryPostReplacementCanonicalReadHandlerForTesting = handler
        }

        func setAgentAdmissionRecoveryFailureCategoryHandlerForTesting(
            _ handler: (@MainActor (UUID) -> WorkspacePersistenceFailureCategory?)?
        ) {
            agentAdmissionRecoveryFailureCategoryHandlerForTesting = handler
        }

        func setAgentAdmissionPersistenceVerificationHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Bool)?
        ) {
            agentAdmissionPersistenceVerificationHandlerForTesting = handler
        }

        func setAgentAdmissionCanonicalSnapshotHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> DomainWorkspaceSnapshot?)?
        ) {
            agentAdmissionCanonicalSnapshotHandlerForTesting = handler
        }

        static func replacingWorkspaceProjectionForTesting(
            _ workspace: WorkspaceModel,
            in snapshot: DomainWorkspaceSnapshot
        ) throws -> DomainWorkspaceSnapshot {
            let documentBytes = try JSONEncoder().encode(workspace)
            let replacement = try DomainWorkspaceSnapshotEncoding(
                document: DomainWorkspaceDocument.decode(
                    documentBytes: documentBytes,
                    fileURL: snapshot.document.fileURL
                ),
                revisions: snapshot.revisions,
                health: snapshot.health,
                contexts: snapshot.contexts
            )
            return try JSONDecoder().decode(
                DomainWorkspaceSnapshot.self,
                from: JSONEncoder().encode(replacement)
            )
        }

        func setWorkspaceSaveAfterAuthoritySnapshotHandlerForTesting(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            workspaceSaveAfterAuthoritySnapshotHandlerForTesting = handler
        }

        func setSystemWorkspaceCreationWillPublishHandlerForTesting(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            systemWorkspaceCreationWillPublishHandlerForTesting = handler
        }

        func resetWorkspaceSaveDiagnosticsForTesting() {
            workspaceSaveAttemptCountByWorkspaceIDForTesting.removeAll()
            workspaceSaveCapturePublicationCountByWorkspaceIDForTesting.removeAll()
            savePathComposeTabReloadCountForTesting = 0
        }

        func hasPendingWorkspaceRenameIntentForTesting(workspaceID: UUID) -> Bool {
            workspaceRenameIntentByID[workspaceID] != nil
        }

        func hasPendingWorkspaceHiddenIntentForTesting(workspaceID: UUID) -> Bool {
            workspaceHiddenIntentByID[workspaceID] != nil
        }

        func hasPendingWorkspaceColorIntentForTesting(workspaceID: UUID) -> Bool {
            workspaceColorIntentByID[workspaceID] != nil
        }

        func workspaceSaveDiagnosticsForTesting(workspaceID: UUID) -> (
            attemptCount: Int,
            capturePublicationCount: Int,
            composeTabReloadCount: Int
        ) {
            (
                attemptCount: workspaceSaveAttemptCountByWorkspaceIDForTesting[workspaceID, default: 0],
                capturePublicationCount: workspaceSaveCapturePublicationCountByWorkspaceIDForTesting[
                    workspaceID,
                    default: 0
                ],
                composeTabReloadCount: savePathComposeTabReloadCountForTesting
            )
        }

        @MainActor
        func debugApplyEditsRebaseProbeSelectionSnapshot(
            workspaceID: UUID?,
            tabID: UUID,
            candidatePaths: [String]
        ) -> ApplyEditsRebaseProbeSelectionSnapshot? {
            guard let workspaceID,
                  let tab = composeTab(for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID))
            else { return nil }
            let slices = StoredSelectionPathNormalization.standardizedSlices(tab.selection.slices)
            let candidates = candidatePaths.compactMap(StoredSelectionPathNormalization.standardizedPath)
            let ranges = candidates.lazy.compactMap { slices[$0] }.first ?? []
            return ApplyEditsRebaseProbeSelectionSnapshot(
                workspaceID: workspaceID,
                tabID: tabID,
                selectionRevision: selectionRevisionForMCP(workspaceID: workspaceID, tabID: tabID),
                ranges: ranges
            )
        }
    #endif

    func debugActiveSelectionRevisionForCurrentTab() -> UInt64 {
        let tabID = activeWorkspace?.activeComposeTabID ?? activeWorkspace?.composeTabs.first?.id
        guard let workspaceID = activeWorkspace?.id else { return 0 }
        return selectionRevision(workspaceID: workspaceID, tabID: tabID)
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

    func markWorkspaceDirty(workspaceID: UUID) {
        bumpStateVersion(for: workspaceID)
    }

    func rootManifest(_ paths: [String]) -> WorkspacePrimaryRootManifest {
        WorkspacePrimaryRootManifest(normalizedPaths: paths.map { fileManager.workspaceRootIdentity(for: $0) })
    }

    private func newestRootProposal(workspaceID: UUID) -> RootEditSaveContext? {
        // Older unresolved proposals remain acknowledgement candidates and own their blockers,
        // but must never become a visible overlay again after a newer edit has finished.
        pendingRootProposals[workspaceID]?.values.first {
            !$0.superseded && $0.context.generation == rootEditGenerationByWorkspaceID[workspaceID]
        }?.context
    }

    func beginExplicitRootEdit(_ workspace: WorkspaceModel, proposedPaths: [String]) -> RootEditSaveContext {
        // Initialize the accepted target before assigning any optimistic roots (legacy included).
        if rootTargets[workspace.id] == nil {
            if let accepted = canonicalRootStateByWorkspaceID[workspace.id]?.repoPaths ?? (domainWorkspaceAuthorityClient == nil ? workspace.repoPaths : nil) {
                acceptRootReconciliationTarget(workspaceID: workspace.id, repoPaths: accepted)
            }
        }
        rootEditGenerationByWorkspaceID[workspace.id, default: 0] += 1
        let context = RootEditSaveContext(
            operationID: UUID(),
            workspaceID: workspace.id,
            generation: rootEditGenerationByWorkspaceID[workspace.id, default: 0],
            previousPaths: workspace.repoPaths,
            proposedPaths: proposedPaths,
            activationGeneration: activeWorkspaceID == workspace.id ? rootActivationGeneration : nil,
            issueIDAtStart: domainWorkspaceAuthorityIssue?.id
        )
        pendingRootProposals[workspace.id, default: [:]][context.operationID] = PendingRootProposal(context: context)
        beginRootReconciliationEdit(workspaceID: workspace.id, operationID: context.operationID)
        return context
    }

    func rootEditIsCurrent(_ context: RootEditSaveContext) -> Bool {
        workspace(withID: context.workspaceID) != nil &&
            rootEditGenerationByWorkspaceID[context.workspaceID] == context.generation &&
            pendingRootProposals[context.workspaceID]?[context.operationID]?.superseded == false
    }

    func supersedeExplicitRootEdits(workspaceID: UUID) {
        rootEditGenerationByWorkspaceID[workspaceID, default: 0] += 1
        for id in pendingRootProposals[workspaceID]?.keys.map(\.self) ?? [] {
            pendingRootProposals[workspaceID]?[id]?.superseded = true
        }
    }

    func endExplicitRootEdit(_ context: RootEditSaveContext) {
        guard pendingRootProposals[context.workspaceID]?.removeValue(forKey: context.operationID) != nil else { return }
        if pendingRootProposals[context.workspaceID]?.isEmpty == true {
            pendingRootProposals.removeValue(forKey: context.workspaceID)
        }
        if let index = workspaceIndex(for: context.workspaceID),
           let paths = newestRootProposal(workspaceID: context.workspaceID)?.proposedPaths ?? canonicalRootStateByWorkspaceID[context.workspaceID]?.repoPaths,
           workspaces[index].repoPaths != paths
        {
            workspaces[index].repoPaths = paths
            bumpStateVersion(for: context.workspaceID)
        }
        endRootReconciliationEdit(workspaceID: context.workspaceID, operationID: context.operationID)
    }

    @discardableResult
    func observeCanonicalRoots(_ workspace: WorkspaceModel, revisions: DomainRevisionState, publishesRoots: Bool = true) -> [String] {
        let manifest = WorkspacePrimaryRootManifest(normalizedPaths: workspace.repoPaths.map { fileManager.workspaceRootIdentity(for: $0) })
        let previous = canonicalRootStateByWorkspaceID[workspace.id]
        guard revisions.workingRevision >= (previous?.revisions.workingRevision ?? 0),
              revisions.savedRevision >= (previous?.revisions.savedRevision ?? 0)
        else {
            return newestRootProposal(workspaceID: workspace.id)?.proposedPaths ?? previous?.repoPaths ?? workspace.repoPaths
        }
        canonicalRootStateByWorkspaceID[workspace.id] = CanonicalRootState(repoPaths: workspace.repoPaths, manifest: manifest, revisions: revisions)
        if let previous, previous.manifest != manifest,
           pendingRootProposals[workspace.id]?.values.contains(where: { !$0.superseded && rootManifest($0.context.proposedPaths) == manifest }) != true
        {
            // This is a genuine external root transition, not a metadata publication or an ack.
            supersedeExplicitRootEdits(workspaceID: workspace.id)
            bumpStateVersion(for: workspace.id)
        }
        recordRepoPathBaseline(for: workspace)
        let projectedPaths = newestRootProposal(workspaceID: workspace.id)?.proposedPaths ?? workspace.repoPaths
        if publishesRoots {
            if let index = workspaceIndex(for: workspace.id), workspaces[index].repoPaths != projectedPaths {
                workspaces[index].repoPaths = projectedPaths
            }
            acceptRootReconciliationTarget(workspaceID: workspace.id, repoPaths: workspace.repoPaths)
            if previous?.manifest != manifest {
                requestRootReconciliation(workspaceID: workspace.id)
            }
        }
        return projectedPaths
    }

    func refreshCanonicalRootState(workspaceID: UUID) async {
        guard let client = domainWorkspaceAuthorityClient else { return }
        let snapshot = await client.canonicalWorkspaceSnapshot(workspaceID)
        guard !rootReconciliationClosing, workspaceIndex(for: workspaceID) != nil else { return }
        guard let snapshot else {
            canonicalRootStateByWorkspaceID.removeValue(forKey: workspaceID)
            supersedeExplicitRootEdits(workspaceID: workspaceID)
            removeRootReconciliationTarget(workspaceID: workspaceID)
            return
        }
        guard snapshot.revisions.workingRevision >= (domainWorkspaceRevisionsByID[workspaceID]?.workingRevision ?? 0),
              snapshot.revisions.savedRevision >= (domainWorkspaceRevisionsByID[workspaceID]?.savedRevision ?? 0) else { return }
        do {
            let canonical = try Self.decodeDomainWorkspaceProjection(documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL)
            applyDomainAuthorityBaseline(workspaceID: workspaceID, revisions: snapshot.revisions, digest: snapshot.document.contentDigest, health: snapshot.health, catalogRevision: domainWorkspaceCatalogRevision)
            observeCanonicalRoots(canonical, revisions: snapshot.revisions)
        } catch { reportDomainProjectionFailure(error) }
    }
}
