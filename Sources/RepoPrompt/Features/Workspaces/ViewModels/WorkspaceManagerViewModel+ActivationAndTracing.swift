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
    // MARK: - Workspace activation ownership

    /// Explicit (non-startup) activation entry: let Window retire any not-yet-dispatched restore.
    /// Harmless when repeated by wrapper entry points.
    func noteNonStartupWorkspaceActivationRequested() {
        onNonStartupWorkspaceActivationRequested?()
    }

    func explicitActivationCancellation(for workspace: WorkspaceModel) -> WorkspaceSwitchResult? {
        explicitActivationCancellation(targetName: workspace.name)
    }

    func explicitActivationCancellation(targetName: String) -> WorkspaceSwitchResult? {
        if isPreparingForWindowClose {
            return .cancelled("Workspace switch to \"\(targetName)\" was cancelled because the window is closing.")
        }
        guard Task.isCancelled else { return nil }
        return .cancelled("Workspace switch to \"\(targetName)\" was cancelled before admission.")
    }

    /// Returns the workspace with the given identifier, if loaded.
    /// Uses index-based lookup for O(1) performance without duplication.
    func workspace(withID id: UUID?) -> WorkspaceModel? {
        guard let id else { return nil }
        // Track membership even when the selected ID has no row yet.
        let rows = workspaces
        guard let idx = workspaceIndexMap[id], rows.indices.contains(idx) else { return nil }
        return rows[idx]
    }

    /// Returns one canonical routing snapshot. Production callers read the runtime authority;
    /// isolated legacy owners use their local catalog. A nil result means authoritative decoding
    /// failed, so routing must stop rather than infer ownership from a stale projection.
    func workspaceRoutingCatalogSnapshot() async -> [WorkspaceModel]? {
        guard let domainWorkspaceAuthorityClient else {
            return workspaces
        }
        let snapshot = await domainWorkspaceAuthorityClient.snapshot()
        #if DEBUG
            await workspaceRoutingAuthorityDidSnapshotHandlerForTesting?()
        #endif
        return decodeDomainWorkspaceRoutingSnapshot(snapshot)
    }

    nonisolated static func qualifiesAsAgentOpenDestination(_ workspace: some WorkspaceMenuItem) -> Bool {
        !workspace.isTemporaryWorkspace && !workspace.isSystemWorkspace
            && !workspace.isHiddenInMenus && workspace.consolidatedIntoWorkspaceID == nil
    }

    private static let agentOpenDirectoryProbe = WorkspaceRootDirectoryProbe()

    static func agentOpenRootsExist(
        _ paths: [String], agentFolder: DomainWorkspaceAuthorityClient.AgentFolder? = nil
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        if paths.isEmpty { return agentFolder == nil }
        let probe = agentOpenDirectoryProbe
        let available = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do { return try await probe.run(paths: paths, attemptID: UUID(), checkpoint: nil) == nil }
                catch { return false }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return false
            }
            let eligible = await group.next() ?? false
            group.cancelAll()
            return eligible && !Task.isCancelled
        }
        guard available else { return false }
        guard let agentFolder else { return true }
        return await agentFolder.isCurrent(in: paths)
    }

    func agentOpenDestinationIsEligible(
        _ workspace: WorkspaceModel, agentFolder: DomainWorkspaceAuthorityClient.AgentFolder? = nil,
        publish: @MainActor @Sendable () -> Bool = { true }
    ) async -> Bool {
        let id = workspace.id
        let paths = workspace.repoPaths
        let requestedName = workspace.name
        guard !Task.isCancelled, Self.qualifiesAsAgentOpenDestination(workspace) else {
            return false
        }
        if let client = domainWorkspaceAuthorityClient {
            #if DEBUG
                await agentOpenPublicationBoundaryForTesting?(id, true)
            #endif
            // The bounded, off-main probe starts only after the catalog gate is held.
            let published = await client.withCanonicalWorkspacePublication(id, validate: { await Self.agentOpenRootsExist(paths, agentFolder: agentFolder) }) { snapshot in
                guard let metadata = snapshot?.document.metadata,
                      metadata.workspaceID == id, metadata.name == requestedName, metadata.repoPaths == paths,
                      !self.pendingConsolidatedRestoreIDs.contains(id), !Task.isCancelled,
                      Self.qualifiesAsAgentOpenDestination(metadata) else { return false }
                return publish()
            }
            #if DEBUG
                await agentOpenPublicationBoundaryForTesting?(id, false)
            #endif
            return published
        }
        let current = try? await Self.loadWorkspaceFromFileAsync(
            at: workspaceFileURL(for: workspace), scheduleNormalizationWriteback: false
        )
        guard let current, current.agentOpenDestination == workspace.agentOpenDestination,
              !pendingConsolidatedRestoreIDs.contains(id), !Task.isCancelled,
              Self.qualifiesAsAgentOpenDestination(current), await Self.agentOpenRootsExist(paths, agentFolder: agentFolder), !Task.isCancelled else { return false }
        return publish()
    }

    /// Read a single destination without replacing the presenting window's catalog or restore classification.
    func savedAgentOpenDestination(id: UUID, client: DomainWorkspaceAuthorityClient) async -> WorkspaceModel? {
        await Self.savedAgentOpenDestination(id: id, client: client, presenter: self)
    }

    static func savedAgentOpenDestination(
        id: UUID, client: DomainWorkspaceAuthorityClient, presenter: WorkspaceManagerViewModel?
    ) async -> WorkspaceModel? {
        guard let record = await client.canonicalWorkspaceSnapshot(id) else { return nil }
        guard let model = try? (presenter?.decodeDomainWorkspaceCatalogRecord(record) ?? WorkspaceDocumentPreparation.decodeRecordBytes(record)),
              qualifiesAsAgentOpenDestination(model) else { return nil }
        if record.revisions.dirtyRevision != nil {
            guard await Self.savedWorkspaceIsUnmarked(id: id, fileURL: record.document.fileURL),
                  await client.canonicalWorkspaceSnapshot(id) == record else { return nil }
        }
        return presenter?.pendingConsolidatedRestoreIDs.contains(id) == true ? nil : model
    }

    enum PersistentFolderOpenSelection {
        case matched(WorkspaceModel)
        case noMatch
        case recoveryBlocked
        case changed
    }

    /// Read-only persistent command admission uses the same saved recovery checks as resolution.
    func persistentFolderOpenSelection(forFolderPath path: String) async throws -> PersistentFolderOpenSelection {
        guard let canonicalRootPath = WorkspaceRootSetKey(paths: [path]).normalizedPaths.first?.lowercased() else {
            throw PersistentFolderOpenError.invalidFolder
        }
        guard let domainWorkspaceAuthorityClient else {
            return WorkspaceFolderOpenResolver.bestEligibleMatch(forFolderPath: path, in: workspaces)
                .map(PersistentFolderOpenSelection.matched) ?? .noMatch
        }
        let selection = try await domainWorkspaceAuthorityClient.exactRootSelection(canonicalRootPath: canonicalRootPath)
        #if DEBUG
            await workspaceRoutingAuthorityDidSnapshotHandlerForTesting?()
        #endif
        switch selection {
        case let .matched(snapshot):
            do {
                return try .matched(Self.decodeDomainWorkspaceProjection(
                    documentBytes: snapshot.document.documentBytes,
                    fileURL: snapshot.document.fileURL
                ))
            } catch {
                reportDomainProjectionFailure(error)
                throw error
            }
        case .noMatch:
            return .noMatch
        case .recoveryBlocked:
            return .recoveryBlocked
        case .changed:
            return .changed
        }
    }

    func decodeDomainWorkspaceRoutingSnapshot(
        _ snapshot: DomainWorkspaceCatalogSnapshot
    ) -> [WorkspaceModel]? {
        do {
            return try snapshot.workspaces.map {
                try Self.decodeDomainWorkspaceProjection(
                    documentBytes: $0.document.documentBytes,
                    fileURL: $0.document.fileURL
                )
            }
        } catch {
            Self.logger.error("Domain workspace routing snapshot decode failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Returns the current index for a workspace ID, validating the cached map.
    /// Safe to call after `await` points where `workspaces` may have been mutated.
    func workspaceIndex(for id: UUID) -> Int? {
        if let idx = workspaceIndexMap[id],
           workspaces.indices.contains(idx),
           workspaces[idx].id == id
        {
            return idx
        }
        // Fallback in case the map is temporarily stale
        return workspaces.firstIndex(where: { $0.id == id })
    }

    nonisolated static func normalizedRepoPathsForComparison(_ paths: [String]) -> [String] {
        paths.map { (($0 as NSString).standardizingPath).lowercased() }
    }

    nonisolated static func repoPathsEquivalent(_ lhs: [String], _ rhs: [String]) -> Bool {
        normalizedRepoPathsForComparison(lhs) == normalizedRepoPathsForComparison(rhs)
    }

    func recordRepoPathBaseline(for workspace: WorkspaceModel) {
        lastSyncedRepoPathsByWorkspaceID[workspace.id] = workspace.repoPaths
    }

    func recordRepoPathBaselines(for workspaces: [WorkspaceModel]) {
        for workspace in workspaces {
            recordRepoPathBaseline(for: workspace)
        }
    }

    func hasLocalRepoPathEdit(for workspace: WorkspaceModel) -> Bool {
        guard let baseline = lastSyncedRepoPathsByWorkspaceID[workspace.id] else { return true }
        return !Self.repoPathsEquivalent(workspace.repoPaths, baseline)
    }

    func drainPendingRepoPathSyncIfNeeded() {
        guard !isRefreshing, !isSwitchingWorkspace,
              let activeWorkspaceID, workspaceIndex(for: activeWorkspaceID) != nil,
              pendingRepoPathSyncWorkspaceIDs.contains(activeWorkspaceID)
        else { return }
        // The shared worker removes membership only when it can actually start.
        requestRootReconciliation(workspaceID: activeWorkspaceID)
        resumePendingRootReconciliation()
    }

    nonisolated static func workspaceForSavePreservingDiskRepoPaths(
        current: WorkspaceModel,
        diskWorkspace: WorkspaceModel?,
        lastSyncedRepoPaths: [String]?,
        modificationDate: Date = Date()
    ) -> (workspace: WorkspaceModel, preservedDiskRepoPaths: Bool) {
        var merged = current
        let hasLocalRootPathEdit = lastSyncedRepoPaths.map { !repoPathsEquivalent(current.repoPaths, $0) } ?? true
        let diskRepoPathsDiffer = diskWorkspace.map { !repoPathsEquivalent($0.repoPaths, current.repoPaths) } == true
        let shouldPreserveDiskRepoPaths = !hasLocalRootPathEdit && diskRepoPathsDiffer

        if shouldPreserveDiskRepoPaths, let diskWorkspace {
            merged.repoPaths = diskWorkspace.repoPaths
        }
        merged.dateModified = modificationDate
        return (merged, shouldPreserveDiskRepoPaths)
    }

    #if DEBUG
        func setWorkspacePersistenceOutcomeOverrideForTesting(_ outcome: WorkspacePersistenceOutcome?) {
            workspacePersistenceOutcomeOverrideForTesting = outcome
        }
    #endif

    // ------------------------------------------------------------------
    // MARK: - Last-search-query Helpers

    // ------------------------------------------------------------------

    /// Returns the persisted last search query for the *active* workspace, or `nil`
    /// if none is present.
    func getLastSearchQuery() -> String? {
        activeWorkspace?.lastSearchQuery
    }

    /// Persists the given query string on the currently active workspace.
    /// No disk I/O is triggered here; the regular polling / save cycle will
    /// flush the change later.
    func setLastSearchQuery(_ query: String) {
        guard let activeId = activeWorkspaceID,
              let idx = workspaces.firstIndex(where: { $0.id == activeId })
        else { return }

        // Avoid needless mutations
        if workspaces[idx].lastSearchQuery != query {
            workspaces[idx].lastSearchQuery = query
            workspaces[idx].dateModified = Date()
            bumpStateVersion(for: activeId)
        }
    }

    @MainActor
    func setActiveChatTabs(_ tabIDs: Set<UUID>) {
        guard tabsWithActiveChat != tabIDs else { return }
        setTabsWithActiveChat(tabIDs)
    }

    var hasPendingSwitchConfirmation: Bool {
        pendingSwitchConfirmationRequest != nil
    }

    func registerSwitchSessionProvider(_ provider: any WorkspaceSwitchSessionProvider) {
        if let agentProvider = provider as? AgentModeWorkspaceSwitchSessionProvider {
            setAgentSwitchSessionProvider(agentProvider)
        }
        switchSessionRegistry.register(provider)
    }

    @MainActor
    func activeSessionSnapshot() -> WorkspaceSwitchSessionSnapshot {
        switchSessionRegistry.snapshot()
    }

    @MainActor
    func cancelActiveSessions(excluding provider: AgentModeWorkspaceSwitchSessionProvider? = nil) async {
        await switchSessionRegistry.cancelActiveSessions(excluding: provider)
    }

    @MainActor
    func cancelActiveSessions(for deletionToken: WorkspaceDeletionCancellationToken?) async {
        await switchSessionRegistry.cancelActiveSessions(for: deletionToken)
    }

    /// Registers a listener for active-workspace switches.
    ///
    /// This compatibility overload intentionally discards the registration token.
    /// Prefer `addWorkspaceDidSwitchListener(label:_:)` when the owner has a
    /// bounded lifetime and needs to unregister during teardown.
    func addWorkspaceDidSwitchListener(_ listener: @escaping (WorkspaceModel?) -> Void) {
        addWorkspaceDidSwitchListener(label: "unknown", listener)
    }

    /// Registers a listener for active-workspace switches and returns a removal token.
    ///
    /// Call `removeWorkspaceDidSwitchListener(_:)` with the returned token when
    /// the owning object is torn down. This keeps listener arrays from retaining
    /// dead weak-capture closures across repeated window/view-model lifetimes.
    /// Agent opens notify listeners under the catalog lock. Schedule store work in a separate task.
    @discardableResult
    func addWorkspaceDidSwitchListener(label: String, _ listener: @escaping (WorkspaceModel?) -> Void) -> UUID {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = UUID()
        workspaceDidSwitchListeners.append(
            WorkspaceDidSwitchListener(
                token: token,
                label: trimmedLabel.isEmpty ? "unknown" : trimmedLabel,
                listener: listener
            )
        )
        return token
    }

    /// Removes a previously registered workspace-switch listener.
    func removeWorkspaceDidSwitchListener(_ token: UUID) {
        workspaceDidSwitchListeners.removeAll { $0.token == token }
    }

    /// Registers a hook that runs immediately before the active workspace is saved.
    ///
    /// The returned token should be removed by owners with finite lifetimes using
    /// `removeBeforeSaveListener(_:)`.
    @discardableResult
    func addBeforeSaveListener(_ listener: @escaping (WorkspaceModel) -> Void) -> UUID {
        let token = UUID()
        beforeSaveListeners.append(BeforeSaveListener(token: token, listener: listener))
        return token
    }

    /// Removes a previously registered before-save listener.
    func removeBeforeSaveListener(_ token: UUID) {
        beforeSaveListeners.removeAll { $0.token == token }
    }

    #if DEBUG
        /// Returns the number of registered workspace-switch listeners for lifecycle tests.
        func test_workspaceDidSwitchListenerCount(label: String? = nil) -> Int {
            guard let label else { return workspaceDidSwitchListeners.count }
            return workspaceDidSwitchListeners.count { $0.label == label }
        }

        /// Returns the number of registered before-save listeners for lifecycle tests.
        func test_beforeSaveListenerCount() -> Int {
            beforeSaveListeners.count
        }
    #endif

    func notifyWorkspaceDidSwitch(_ workspace: WorkspaceModel?) {
        for (index, listenerRecord) in workspaceDidSwitchListeners.enumerated() {
            #if DEBUG
                let listenerStartMS = restorePerfRecorder.timestampMSIfEnabled()
            #endif
            listenerRecord.listener(workspace)
            #if DEBUG
                restorePerfRecorder.event(
                    "workspaceSwitch.listener",
                    fields: [
                        "index": "\(index)",
                        "label": listenerRecord.label,
                        "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                        "hasWorkspace": "\(workspace != nil)",
                        "duration": listenerStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                        "outcome": "completed"
                    ]
                )
            #endif
        }
    }

    /// Method to register a callback for when initialization is complete
    func onceInitialized(_ callback: @escaping () -> Void) {
        if isInitialized {
            // If already initialized, execute immediately
            callback()
        } else {
            // Store callbacks for later execution
            initializationCallbacks.append(callback)
        }
    }

    private func onceSwitchingComplete(_ callback: @escaping () -> Void) {
        if !isSwitchingWorkspace {
            callback()
        } else {
            switchingCompletionCallbacks.append(callback)
        }
    }

    /// Async helper to await initialization completion.
    func awaitInitialized() async {
        if isInitialized, !isSwitchingWorkspace {
            return
        }
        await withCheckedContinuation { continuation in
            onceInitialized { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                if !isSwitchingWorkspace {
                    continuation.resume()
                    return
                }
                onceSwitchingComplete {
                    continuation.resume()
                }
            }
        }
    }

    /// Method to mark initialization as complete and trigger callback
    func completeInitialization() {
        guard !isInitialized else { return }

        markInitialized()

        // Execute callbacks if any
        let callbacks = initializationCallbacks
        initializationCallbacks.removeAll()
        StartupPhaseLog.mark(.managerInitialized, window: promptViewModel.windowID, fields: ["callbacks": callbacks.count])
        for callback in callbacks {
            callback()
        }
    }

    func notifySwitchingComplete() {
        guard !switchingCompletionCallbacks.isEmpty else { return }
        let callbacks = switchingCompletionCallbacks
        switchingCompletionCallbacks.removeAll()
        for callback in callbacks {
            callback()
        }
    }

    @MainActor
    final class WorkspaceSwitchOverlayVisibilityGate {
        private var restoreStateReady = false
        private var primaryRootsVisible = false
        private var didHide = false
        let hide: () -> Void

        init(hide: @escaping () -> Void) {
            self.hide = hide
        }

        func markRestoreStateReady() {
            restoreStateReady = true
            hideIfReady()
        }

        func markPrimaryRootsVisible() {
            primaryRootsVisible = true
            hideIfReady()
        }

        private func hideIfReady() {
            guard restoreStateReady, primaryRootsVisible, !didHide else { return }
            didHide = true
            hide()
        }
    }

    // ------------------------------------------------------------------
    // MARK: - Change tracking / diff helpers

    // ------------------------------------------------------------------

    // MARK: - Files/Directories

    var workspaceIndexFileURL: URL {
        currentBaseRoot.appendingPathComponent("workspacesIndex.json")
    }

    func shouldShowWorkspaceSwitchOverlay(for _: WorkspaceModel) -> Bool {
        isInitialized
    }

    func showWorkspaceSwitchOverlay(for workspace: WorkspaceModel) {
        setWorkspaceSwitchOverlay(state: WorkspaceSwitchOverlayState(
            targetWorkspaceName: workspace.name,
            startedAt: Date()
        ), visible: true)
        postWorkspaceSwitchOverlayChangeNotification()
        logWorkspaceSwitch("overlay shown workspace=\"\(workspace.name)\"")
        #if DEBUG
            debugRecordWorkspaceSwitchOverlayShown(for: workspace)
        #endif
    }

    func hideWorkspaceSwitchOverlay(reason: String) {
        let wasVisible = isWorkspaceSwitchOverlayVisible || workspaceSwitchOverlayState != nil
        setWorkspaceSwitchOverlay(state: nil, visible: false)
        postWorkspaceSwitchOverlayChangeNotification()
        if wasVisible {
            logWorkspaceSwitch("overlay dismissed reason=\(reason)")
            #if DEBUG
                debugRecordWorkspaceSwitchOverlayHidden(reason: reason)
            #endif
        }
    }

    private func postWorkspaceSwitchOverlayChangeNotification() {
        NotificationCenter.default.post(
            name: .workspaceSwitchOverlayDidChange,
            object: self,
            userInfo: ["isVisible": isWorkspaceSwitchOverlayVisible]
        )
    }

    private static var isWorkspaceSwitchLoggingEnabled: Bool {
        UserDefaults.standard.bool(forKey: "enableWorkspaceSwitchLogging")
    }

    func logWorkspaceSwitch(_ message: String) {
        guard Self.isWorkspaceSwitchLoggingEnabled else { return }
        Self.logger.debug("\(message)")
    }

    #if DEBUG
        func debugArmCodemapFullLoad(
            targetWorkspaceName: String,
            pollIntervalMilliseconds: Int,
            timeoutMilliseconds: Int
        ) -> Result<CodemapFullLoadCorrelation, CodemapFullLoadArmError> {
            let matches = workspaces.filter { $0.name == targetWorkspaceName }
            guard !matches.isEmpty else { return .failure(.targetNotFound) }
            guard matches.count == 1, let target = matches.first else {
                return .failure(.targetAmbiguous)
            }
            guard activeWorkspaceID != target.id else {
                return .failure(.targetAlreadyActive)
            }
            let correlation = CodemapFullLoadCorrelation(
                armID: UUID(),
                targetWorkspaceID: target.id,
                targetWorkspaceName: target.name,
                pollIntervalMilliseconds: pollIntervalMilliseconds,
                timeoutMilliseconds: timeoutMilliseconds,
                armedUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
                operationID: nil,
                acceptedUptimeNanoseconds: nil,
                switchResult: .pending,
                invalidReason: nil
            )
            codemapFullLoadCorrelation = correlation
            return .success(correlation)
        }

        @discardableResult
        func debugClearCodemapFullLoad(armID: UUID? = nil) -> Bool {
            guard let correlation = codemapFullLoadCorrelation,
                  armID == nil || correlation.armID == armID
            else { return false }
            codemapFullLoadCorrelation = nil
            return true
        }

        func debugCodemapFullLoadCorrelationSnapshot(
            armID: UUID? = nil
        ) -> CodemapFullLoadCorrelation? {
            guard let correlation = codemapFullLoadCorrelation,
                  armID == nil || correlation.armID == armID
            else { return nil }
            return correlation
        }

        func debugInvalidateCodemapFullLoad(armID: UUID, reason: String) {
            guard var correlation = codemapFullLoadCorrelation,
                  correlation.armID == armID
            else { return }
            correlation.invalidReason = reason
            codemapFullLoadCorrelation = correlation
        }

        func debugRecordCodemapFullLoadAccepted(
            operationID: UUID,
            targetWorkspaceID: UUID
        ) {
            guard var correlation = codemapFullLoadCorrelation else { return }
            if correlation.operationID != nil || correlation.targetWorkspaceID != targetWorkspaceID {
                correlation.invalidReason = "switch_operation_superseded_or_wrong_target"
            } else {
                _ = correlation.recordAccepted(
                    operationID: operationID,
                    targetWorkspaceID: targetWorkspaceID,
                    uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds
                )
            }
            codemapFullLoadCorrelation = correlation
        }

        func debugRecordCodemapFullLoadCompletion(
            operationID: UUID,
            result: WorkspaceSwitchResult
        ) {
            guard var correlation = codemapFullLoadCorrelation else { return }
            _ = correlation.recordCompletion(operationID: operationID, result: result)
            codemapFullLoadCorrelation = correlation
        }

        func debugStartWorkspaceOpenTrace(
            targetWorkspace: WorkspaceModel,
            previousWorkspace: WorkspaceModel?,
            operationID: UUID,
            switchStartMS: Double
        ) {
            let previousName = previousWorkspace?.name ?? "nil"
            let expectedPrimaryRootCount = uniqueWorkspaceRootLoadRequests(
                for: Self.loadableRepoPaths(for: targetWorkspace)
            ).count
            currentWorkspaceOpenTrace = WorkspaceOpenTrace(
                id: UUID(),
                managerID: instanceID,
                previousWorkspaceID: previousWorkspace?.id,
                previousWorkspaceName: previousName,
                targetWorkspaceID: targetWorkspace.id,
                targetWorkspaceName: targetWorkspace.name,
                direction: "\(previousName)->\(targetWorkspace.name)",
                operationID: operationID,
                acceptedUptimeNanoseconds: codemapFullLoadCorrelation.flatMap {
                    $0.operationID == operationID ? $0.acceptedUptimeNanoseconds : nil
                },
                switchStartMS: switchStartMS,
                expectedPrimaryRootCount: expectedPrimaryRootCount
            )
        }

        func debugFinishWorkspaceOpenTrace() {
            if let trace = currentWorkspaceOpenTrace {
                lastWorkspaceOpenTrace = trace
            }
            currentWorkspaceOpenTrace = nil
        }

        func debugWorkspaceOpenTraceFields() -> [String: String] {
            guard let trace = currentWorkspaceOpenTrace else { return [:] }
            return [
                "workspaceSwitchID": trace.id.uuidString,
                "workspaceSwitchDirection": trace.direction,
                "managerID": String(trace.managerID.uuidString.prefix(8)),
                "targetWorkspaceID": restorePerfRecorder.shortID(trace.targetWorkspaceID),
                "targetWorkspaceName": trace.targetWorkspaceName,
                "expectedPrimaryRoots": "\(trace.expectedPrimaryRootCount)"
            ]
        }

        private func debugDurationSinceSwitchBegin(_ nowMS: Double, trace: WorkspaceOpenTrace) -> String {
            restorePerfRecorder.formatMS(nowMS - trace.switchStartMS)
        }

        private func debugDurationSinceLoadWorkspaceFoldersBegin(_ nowMS: Double, trace: WorkspaceOpenTrace) -> String {
            trace.loadWorkspaceFoldersStartMS.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notMeasured"
        }

        private func debugWorkspaceSearchReadinessStateName() -> String {
            switch workspaceSearchReadinessState {
            case .idle:
                "idle"
            case .activating:
                "activating"
            case .loadingCatalog:
                "loadingCatalog"
            case .buildingIndexes:
                "buildingIndexes"
            case .ready:
                "ready"
            case .degraded:
                "degraded"
            }
        }

        private func debugRecordWorkspaceSwitchOverlayShown(for workspace: WorkspaceModel) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.overlayShownMS = nowMS
            currentWorkspaceOpenTrace = trace
            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            restorePerfRecorder.event("workspaceSwitch.overlay.shown", fields: fields)
        }

        private func debugRecordWorkspaceSwitchOverlayHidden(reason: String) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.overlayHiddenMS = nowMS
            trace.hideReason = reason
            currentWorkspaceOpenTrace = trace
            lastWorkspaceOpenTrace = trace
            var fields = debugWorkspaceOpenTraceFields()
            fields["reason"] = reason
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["visibleDuration"] = trace.overlayShownMS.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notMeasured"
            fields["durationAfterAllPrimaryRootsVisible"] = trace.allPrimaryRootsVisibleMS.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notAvailable"
            fields["allPrimaryRootsVisible"] = "\(trace.allPrimaryRootsVisibleMS != nil)"
            fields["attachedPrimaryRoots"] = "\(trace.attachedPrimaryRootCount)"
            fields["failureCount"] = "\(trace.failureCount)"
            fields["readinessState"] = debugWorkspaceSearchReadinessStateName()
            restorePerfRecorder.event("workspaceSwitch.overlay.hidden", fields: fields)
        }

        func debugRecordLoadWorkspaceFoldersStart(for workspace: WorkspaceModel) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.loadWorkspaceFoldersStartMS = nowMS
            currentWorkspaceOpenTrace = trace
            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.traceStart", fields: fields)
        }

        func debugRootLoadContext(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            request: WorkspaceRootLoadRequest
        ) -> WorkspaceRootLoadDiagnostics.Context? {
            guard let trace = currentWorkspaceOpenTrace else { return nil }
            return WorkspaceRootLoadDiagnostics.Context(
                workspaceSwitchID: trace.id,
                workspaceID: workspace.id,
                generation: hydrationGeneration,
                rootIndex: request.rootIndex,
                rootName: request.rootName,
                switchStartMS: trace.switchStartMS,
                loadWorkspaceFoldersStartMS: trace.loadWorkspaceFoldersStartMS
            )
        }

        func debugRecordUserRootLoadStart(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            request: WorkspaceRootLoadRequest
        ) {
            guard let trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["generation"] = "\(hydrationGeneration)"
            fields["rootIndex"] = "\(request.rootIndex)"
            fields["rootName"] = request.rootName
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.userRootLoad.start", fields: fields)
        }

        func debugRecordRootShellPossible(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            request: WorkspaceRootLoadRequest,
            rootRecord: WorkspaceRootRecord
        ) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            if trace.firstRootShellPossibleMS == nil {
                trace.firstRootShellPossibleMS = nowMS
            }
            trace.rootShellPossibleByRootID[rootRecord.id] = nowMS
            if trace.rootShellPossibleByRootID.count >= trace.expectedPrimaryRootCount {
                trace.allRootShellsPossibleMS = nowMS
            }
            currentWorkspaceOpenTrace = trace

            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["generation"] = "\(hydrationGeneration)"
            fields["rootIndex"] = "\(request.rootIndex)"
            fields["rootName"] = request.rootName
            fields["rootID"] = restorePerfRecorder.shortID(rootRecord.id)
            fields["catalogCompleteAtPossible"] = "true"
            fields["possiblePrimaryRoots"] = "\(trace.rootShellPossibleByRootID.count)"
            fields["expectedPrimaryRoots"] = "\(trace.expectedPrimaryRootCount)"
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.rootShellPossible", fields: fields)
        }

        func debugRecordRootShellAttach(
            workspace: WorkspaceModel,
            rootRecord: WorkspaceRootRecord?,
            request: WorkspaceRootLoadRequest,
            attachedPrimaryRoots: Int,
            failureCount: Int,
            attachDurationMS: Double?,
            outcome: String,
            error: String? = nil
        ) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.attachedPrimaryRootCount = attachedPrimaryRoots
            trace.failureCount = failureCount
            currentWorkspaceOpenTrace = trace

            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["rootIndex"] = "\(request.rootIndex)"
            fields["rootName"] = request.rootName
            fields["rootID"] = restorePerfRecorder.shortID(rootRecord?.id)
            fields["attachedPrimaryRoots"] = "\(attachedPrimaryRoots)"
            fields["visibleRootCount"] = "\(fileManager.visibleRootFolders.count)"
            fields["expectedRootCount"] = "\(trace.expectedPrimaryRootCount)"
            fields["failureCount"] = "\(failureCount)"
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
            fields["attachDuration"] = attachDurationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
            fields["attachMode"] = "barrier"
            fields["catalogCompleteAtAttach"] = "true"
            fields["rootShellPossibleGap"] = rootRecord.flatMap { trace.rootShellPossibleByRootID[$0.id] }.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notMeasured"
            fields["outcome"] = outcome
            if let error {
                fields["error"] = error
            }
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.rootShellAttach", fields: fields)

            if outcome == "success", trace.firstPrimaryRootVisibleMS == nil {
                trace.firstPrimaryRootVisibleMS = nowMS
                currentWorkspaceOpenTrace = trace
                var firstFields = fields
                firstFields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
                firstFields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
                restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.firstPrimaryRootVisible", fields: firstFields)
            }
        }

        func debugRecordAllPrimaryRootsVisible(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            attachedPrimaryRoots: Int,
            expectedPrimaryRoots: Int,
            failureCount: Int,
            rootAttachLoopDurationMS: Double?,
            reorderChanged: Bool
        ) {
            guard var trace = currentWorkspaceOpenTrace else { return }
            let nowMS = restorePerfRecorder.timestampMS()
            trace.attachedPrimaryRootCount = attachedPrimaryRoots
            trace.failureCount = failureCount
            trace.allPrimaryRootsVisibleMS = nowMS
            currentWorkspaceOpenTrace = trace
            var fields = debugWorkspaceOpenTraceFields()
            fields["workspaceID"] = restorePerfRecorder.shortID(workspace.id)
            fields["workspaceName"] = workspace.name
            fields["generation"] = "\(hydrationGeneration)"
            fields["attachedPrimaryRoots"] = "\(attachedPrimaryRoots)"
            fields["expectedPrimaryRoots"] = "\(expectedPrimaryRoots)"
            fields["failureCount"] = "\(failureCount)"
            fields["durationSinceSwitchBegin"] = debugDurationSinceSwitchBegin(nowMS, trace: trace)
            fields["durationSinceLoadWorkspaceFoldersBegin"] = debugDurationSinceLoadWorkspaceFoldersBegin(nowMS, trace: trace)
            fields["rootAttachLoopDuration"] = rootAttachLoopDurationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
            fields["reorderChanged"] = "\(reorderChanged)"
            fields["outcome"] = (attachedPrimaryRoots == expectedPrimaryRoots && failureCount == 0) ? "success" : "incomplete"
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.allPrimaryRootsVisible", fields: fields)

            var summaryFields = fields
            summaryFields["firstRootShellPossibleDuration"] = trace.firstRootShellPossibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) } ?? "notMeasured"
            summaryFields["allRootShellsPossibleDuration"] = trace.allRootShellsPossibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) } ?? "notMeasured"
            summaryFields["firstRootShellVisibleDuration"] = trace.firstPrimaryRootVisibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) } ?? "notMeasured"
            summaryFields["allRootShellsVisibleDuration"] = restorePerfRecorder.formatMS(nowMS - trace.switchStartMS)
            let firstPossibleToVisibleGap: String = if let possible = trace.firstRootShellPossibleMS, let visible = trace.firstPrimaryRootVisibleMS {
                restorePerfRecorder.formatMS(visible - possible)
            } else {
                "notMeasured"
            }
            summaryFields["firstRootShellPossibleToVisibleGap"] = firstPossibleToVisibleGap
            summaryFields["allRootShellsPossibleToVisibleGap"] = trace.allRootShellsPossibleMS.map { restorePerfRecorder.formatMS(nowMS - $0) } ?? "notMeasured"
            summaryFields["catalogCompleteAtAllVisible"] = "true"
            summaryFields["attachMode"] = "barrier"
            summaryFields["rootCatalogFailedAfterVisible"] = "false"
            restorePerfRecorder.event("workspaceSwitch.loadWorkspaceFolders.rootVisibilitySummary", fields: summaryFields)
        }

        func debugRebuildSearchIndex(
            from snapshot: WorkspaceSearchCatalogSnapshot,
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64
        ) async -> (generation: UInt64, durationMS: Double?) {
            let startMS = restorePerfRecorder.timestampMSIfEnabled()
            let indexedGeneration = await workspaceSearchService.rebuildIndex(from: snapshot)
            let durationMS = startMS.map { restorePerfRecorder.elapsedMS(since: $0) }
            restorePerfRecorder.event(
                "workspaceSwitch.searchIndexRebuild.end",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "generation": "\(hydrationGeneration)",
                    "catalogGeneration": "\(snapshot.generation)",
                    "indexedGeneration": "\(indexedGeneration)",
                    "indexedPathCount": "\(snapshot.entries.count)",
                    "duration": durationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
                ], uniquingKeysWith: { _, new in new })
            )
            return (indexedGeneration, durationMS)
        }

        func debugWarmPathLookupIndexes(
            workspace: WorkspaceModel,
            hydrationGeneration: UInt64,
            catalogGeneration: UInt64
        ) async -> (generation: UInt64, durationMS: Double?) {
            let startMS = restorePerfRecorder.timestampMSIfEnabled()
            let warmedGeneration = await fileManager.workspaceFileContextStore.warmPathLookupIndexes(rootScope: .visibleWorkspace)
            let durationMS = startMS.map { restorePerfRecorder.elapsedMS(since: $0) }
            restorePerfRecorder.event(
                "workspaceSwitch.pathLookupWarm.end",
                fields: debugWorkspaceOpenTraceFields().merging([
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "generation": "\(hydrationGeneration)",
                    "catalogGeneration": "\(catalogGeneration)",
                    "warmedGeneration": "\(warmedGeneration)",
                    "duration": durationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured"
                ], uniquingKeysWith: { _, new in new })
            )
            return (warmedGeneration, durationMS)
        }

        func debugWorkspaceOpenTraceSnapshot() -> [String: Any] {
            func optionalValue(_ value: (some Any)?) -> Any {
                value.map { $0 as Any } ?? NSNull()
            }

            func payload(_ trace: WorkspaceOpenTrace?) -> Any {
                guard let trace else { return NSNull() }
                let nowMS = restorePerfRecorder.timestampMS()
                let overlayVisibleMS: Any = if let hidden = trace.overlayHiddenMS, let shown = trace.overlayShownMS {
                    restorePerfRecorder.formatMS(hidden - shown)
                } else if let shown = trace.overlayShownMS {
                    restorePerfRecorder.formatMS(nowMS - shown)
                } else {
                    NSNull()
                }
                let overlayClearAfterAllRootsMS: Any = if let hidden = trace.overlayHiddenMS, let allRoots = trace.allPrimaryRootsVisibleMS {
                    restorePerfRecorder.formatMS(hidden - allRoots)
                } else {
                    NSNull()
                }
                return [
                    "workspace_switch_id": trace.id.uuidString,
                    "direction": trace.direction,
                    "operation_id": trace.operationID.uuidString,
                    "accepted_uptime_ns": optionalValue(trace.acceptedUptimeNanoseconds),
                    "previous_workspace_id": optionalValue(trace.previousWorkspaceID?.uuidString),
                    "previous_workspace_name": trace.previousWorkspaceName,
                    "target_workspace_id": trace.targetWorkspaceID.uuidString,
                    "target_workspace_name": trace.targetWorkspaceName,
                    "expected_primary_roots": trace.expectedPrimaryRootCount,
                    "attached_primary_roots": trace.attachedPrimaryRootCount,
                    "failure_count": trace.failureCount,
                    "overlay_visible_ms": overlayVisibleMS,
                    "first_primary_root_visible_ms": optionalValue(trace.firstPrimaryRootVisibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) }),
                    "all_primary_roots_visible_ms": optionalValue(trace.allPrimaryRootsVisibleMS.map { restorePerfRecorder.formatMS($0 - trace.switchStartMS) }),
                    "overlay_clear_after_all_roots_ms": overlayClearAfterAllRootsMS,
                    "hide_reason": optionalValue(trace.hideReason)
                ]
            }

            return [
                "current": payload(currentWorkspaceOpenTrace),
                "last_completed": payload(lastWorkspaceOpenTrace)
            ]
        }
    #endif

    // Removed - now using free function defaultWorkspaceRoot()

    nonisolated func directoryName(for workspace: WorkspaceModel) -> String {
        DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id)
    }

    func workspaceDirectory(for workspace: WorkspaceModel) -> URL {
        workspaceDirectory(for: workspace, baseRoot: currentBaseRoot)
    }

    nonisolated func workspaceDirectory(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: baseRoot)
    }

    func workspaceFileURL(for workspace: WorkspaceModel) -> URL {
        if domainWorkspaceAuthorityClient != nil,
           let authoritativeURL = domainWorkspaceFileURLsByID[workspace.id]
        {
            return authoritativeURL
        }
        return workspaceFileURL(for: workspace, baseRoot: currentBaseRoot)
    }

    /// A projection-only removal must use the accepted document witness, not a synthesized
    /// filename when the authority-backed catalog has lost its registration.
    func qualifiedUnavailableTabDocument(for workspace: WorkspaceModel) -> URL? {
        if workspace.isEphemeral { return workspaceFileURL(for: workspace).standardizedFileURL }
        guard workspace.consolidatedIntoWorkspaceID == nil else { return nil }
        if domainWorkspaceAuthorityClient != nil {
            guard let document = domainWorkspaceFileURLsByID[workspace.id]?.standardizedFileURL,
                  domainWorkspaceHealthByID[workspace.id]?.acceptsMutations != false,
                  workspaceDirectory(for: workspace, baseRoot: AgentSessionDataService.defaultWorkspaceRootURL()).standardizedFileURL.path
                  == document.deletingLastPathComponent().path
            else { return nil }
            return document
        }
        return workspaceFileURL(for: workspace).standardizedFileURL
    }

    nonisolated func workspaceFileURL(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        Self.documentURL(for: workspace, baseRoot: baseRoot)
    }

    nonisolated static func documentURL(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        // Keep document identity separate from transient sidecars, including read-only lookup
        // of legacy ephemeral documents. Save admission still rejects ephemeral workspaces.
        let directory = workspace.customStoragePath ?? baseRoot.appendingPathComponent(DomainWorkspaceStoragePath.directoryName(name: workspace.name, id: workspace.id))
        return directory.appendingPathComponent("workspace.json")
    }

    nonisolated func chatsFolder(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        workspaceDirectory(for: workspace, baseRoot: baseRoot)
            .appendingPathComponent("Chats", isDirectory: true)
    }

    func gitDataDirectory(for workspace: WorkspaceModel) -> URL {
        gitDataDirectory(for: workspace, baseRoot: currentBaseRoot)
    }

    nonisolated func gitDataDirectory(for workspace: WorkspaceModel, baseRoot: URL) -> URL {
        workspaceDirectory(for: workspace, baseRoot: baseRoot)
            .appendingPathComponent("_git_data", isDirectory: true)
    }

    func gitDataTabDirectory(for workspace: WorkspaceModel, tabID: UUID) -> URL {
        gitDataTabDirectory(for: workspace, tabID: tabID, baseRoot: currentBaseRoot)
    }

    nonisolated func gitDataTabDirectory(for workspace: WorkspaceModel, tabID: UUID, baseRoot: URL) -> URL {
        gitDataDirectory(for: workspace, baseRoot: baseRoot)
            .appendingPathComponent(tabID.uuidString, isDirectory: true)
    }

    nonisolated func ensureBaseRootExists(at baseRoot: URL) throws {
        try AppProfileLocations.current.validateMetadataFile(baseRoot)
        let fm = FileManager.default
        if !fm.fileExists(atPath: baseRoot.path) {
            try fm.createDirectory(at: baseRoot, withIntermediateDirectories: true)
        }
    }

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

        func setWorkspaceSaveConflictHandlerForTesting(_ handler: (([String: String]) -> Void)?) {
            workspaceSaveConflictHandlerForTesting = handler
        }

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
}
