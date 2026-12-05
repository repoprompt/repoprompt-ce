import Combine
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
    package func roots() -> [WorkspaceRootRecord] {
        rootLoadOrder.compactMap { rootStatesByID[$0]?.root }
    }

    package func rootRecords(forRootFolderPaths rootFolderPaths: [String], includeSystemRoots: Bool = true) -> [WorkspaceRootRecord] {
        let standardizedRootPaths = Set(rootFolderPaths.map { ($0 as NSString).standardizingPath })
        guard !standardizedRootPaths.isEmpty else { return [] }
        return rootLoadOrder.compactMap { rootID in
            guard let root = rootStatesByID[rootID]?.root,
                  standardizedRootPaths.contains(root.standardizedFullPath),
                  includeSystemRoots || !root.isSystemRoot
            else {
                return nil
            }
            return root
        }
    }

    package func fileSystemDeltaEvents() -> AsyncStream<WorkspaceFileSystemDeltaEvent> {
        let streamID = UUID()
        return AsyncStream { continuation in
            fileSystemDeltaContinuations[streamID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeFileSystemDeltaContinuation(id: streamID) }
            }
        }
    }

    func removeFileSystemDeltaContinuation(id: UUID) {
        fileSystemDeltaContinuations.removeValue(forKey: id)
    }

    package func appliedIndexEvents() -> AsyncStream<WorkspaceAppliedIndexBatchEvent> {
        let streamID = UUID()
        return AsyncStream { continuation in
            appliedIndexContinuations[streamID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeAppliedIndexContinuation(id: streamID) }
            }
        }
    }

    func removeAppliedIndexContinuation(id: UUID) {
        appliedIndexContinuations.removeValue(forKey: id)
    }

    func searchCatalogChangeEvents(
        rootScope: WorkspaceLookupRootScope = .visibleWorkspace
    ) -> AsyncStream<WorkspaceSearchCatalogChangeEvent> {
        let streamID = UUID()
        return AsyncStream { continuation in
            searchCatalogChangeContinuations[streamID] = (rootScope, continuation)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSearchCatalogChangeContinuation(id: streamID) }
            }
        }
    }

    func removeSearchCatalogChangeContinuation(id: UUID) {
        searchCatalogChangeContinuations.removeValue(forKey: id)
    }

    package func startWatchingRoot(id rootID: UUID) async throws {
        let state = try state(for: rootID)
        let key = WatcherInfrastructureKey(rootID: rootID, lifetimeID: state.lifetimeID)
        let demandGeneration = (explicitWatcherDemandGenerationByKey[key] ?? 0) &+ 1
        explicitWatcherDemandGenerationByKey[key] = demandGeneration
        explicitWatcherDemandRootIDs.insert(rootID)
        do {
            try await reconcileAggregateWatcherDemand(rootID: rootID)
        } catch {
            if explicitWatcherDemandGenerationByKey[key] == demandGeneration,
               isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: key.lifetimeID)
            {
                explicitWatcherDemandRootIDs.remove(rootID)
                try? await reconcileAggregateWatcherDemand(rootID: rootID)
            }
            throw error
        }
    }

    func recoverActiveWatcherIfNeeded(
        rootID: UUID,
        expectedLifetimeID: UUID,
        service: FileSystemService
    ) async {
        guard let state = rootStatesByID[rootID],
              state.lifetimeID == expectedLifetimeID,
              state.service === service,
              hasAggregateWatcherDemand(rootID: rootID, lifetimeID: expectedLifetimeID)
        else { return }
        do {
            // Re-enter the existing owner setup flight. It closes/drains the
            // poisoned ingress, replaces/crawls the service, and reattaches it.
            try await ensureWatcherInfrastructure(state: state, rootID: rootID)
        } catch {
            // A failed owner recovery remains fail-closed. The demand owner can
            // retry through the normal lifecycle; this signal is not a watchdog.
        }
    }

    func withSeededPublicationRecoveryPermits<T>(
        _ pendingRoots: [PendingSeededRoot],
        _ body: () -> T?
    ) -> T? {
        let orderedRoots = pendingRoots.sorted {
            $0.state.service.diagnosticRootToken.uuidString
                < $1.state.service.diagnosticRootToken.uuidString
        }
        var permits: [FileSystemServiceFSEventRecoveryPublicationPermit] = []
        var lockedServiceTokens = Set<UUID>()
        permits.reserveCapacity(orderedRoots.count)

        for pending in orderedRoots {
            guard let proof = pending.activationProof,
                  lockedServiceTokens.insert(pending.state.service.diagnosticRootToken).inserted,
                  let permit = pending.state.service.acquireSeededPublicationRecoveryPermit(proof)
            else {
                for permit in permits.reversed() {
                    permit.release()
                }
                return nil
            }
            permits.append(permit)
        }

        defer {
            for permit in permits.reversed() {
                permit.release()
            }
        }
        return body()
    }

    func ensureWatcherInfrastructure(state: RootState, rootID: UUID) async throws {
        let key = WatcherInfrastructureKey(rootID: rootID, lifetimeID: state.lifetimeID)
        guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: key.lifetimeID) else {
            throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(state.root.standardizedFullPath)
        }
        if let flight = watcherInfrastructureFlightsByKey[key] {
            #if DEBUG
                if let watcherInfrastructureDidJoinFlightHandler {
                    await watcherInfrastructureDidJoinFlightHandler(rootID, key.lifetimeID)
                }
            #endif
            try await awaitWatcherInfrastructureFlight(flight)
            return
        }

        let flightID = UUID()
        let rootPath = state.root.standardizedFullPath
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            do {
                try await performWatcherInfrastructureSetup(key: key, rootPath: rootPath)
                await clearWatcherInfrastructureFlight(key: key, expectedID: flightID)
            } catch {
                await clearWatcherInfrastructureFlight(key: key, expectedID: flightID)
                throw error
            }
        }
        let flight = WatcherInfrastructureFlight(id: flightID, task: task)
        watcherInfrastructureFlightsByKey[key] = flight
        try await awaitWatcherInfrastructureFlight(flight)
    }

    func awaitWatcherInfrastructureFlight(_ flight: WatcherInfrastructureFlight) async throws {
        let race = WatcherInfrastructureTaskWaitRace()
        Task {
            let result = await flight.task.result
            race.resolve(result)
        }
        try await withTaskCancellationHandler {
            try await race.value()
        } onCancel: {
            race.cancel()
        }
    }

    func clearWatcherInfrastructureFlight(key: WatcherInfrastructureKey, expectedID: UUID) {
        guard watcherInfrastructureFlightsByKey[key]?.id == expectedID else { return }
        watcherInfrastructureFlightsByKey.removeValue(forKey: key)
    }

    func performWatcherInfrastructureSetup(
        key: WatcherInfrastructureKey,
        rootPath: String
    ) async throws {
        while true {
            guard let state = rootStatesByID[key.rootID],
                  state.lifetimeID == key.lifetimeID,
                  hasAggregateWatcherDemand(rootID: key.rootID, lifetimeID: key.lifetimeID)
            else {
                throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(rootPath)
            }

            let subscription: WorkspaceFileSystemIngressCoordinator.Subscription
            if let attachment = watcherPublisherAttachmentsByKey[key],
               publisherIngressCoordinator.isPublisherIngressOpen(attachment.subscription)
            {
                subscription = attachment.subscription
            } else {
                state.service.fseventRecoverySignal.clear()
                watcherPublisherAttachmentsByKey.removeValue(forKey: key)?.cancellable.cancel()
                guard let attachedSubscription = try await attachPublisherIngress(
                    state: state,
                    key: key
                ) else {
                    guard isRootLifetimeCurrent(rootID: key.rootID, expectedLifetimeID: key.lifetimeID),
                          hasAggregateWatcherDemand(rootID: key.rootID, lifetimeID: key.lifetimeID)
                    else {
                        throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(rootPath)
                    }
                    continue
                }
                subscription = attachedSubscription
            }

            do {
                try await reconcileWatcherServiceState(state.service, rootID: key.rootID)
                await waitForCurrentPublisherIngress(rootIDs: [key.rootID])
            } catch {
                removeWatcherPublisherAttachment(key: key, subscription: subscription)
                await waitForCurrentPublisherIngress(rootIDs: [key.rootID])
                if let activationError = error as? FileSystemWatcherActivationError,
                   case .eventIDsWrapped = activationError
                {
                    try await recoverWrappedWatcherService(
                        rootID: key.rootID,
                        expectedLifetimeID: key.lifetimeID,
                        rootPath: rootPath,
                        failedService: state.service
                    )
                    continue
                }
                if isRootLifetimeCurrent(rootID: key.rootID, expectedLifetimeID: key.lifetimeID) {
                    try? await reconcileWatcherServiceState(state.service, rootID: key.rootID)
                    await waitForCurrentPublisherIngress(rootIDs: [key.rootID])
                }
                throw error
            }

            guard isRootLifetimeCurrent(rootID: key.rootID, expectedLifetimeID: key.lifetimeID),
                  hasAggregateWatcherDemand(rootID: key.rootID, lifetimeID: key.lifetimeID)
            else {
                removeWatcherPublisherAttachment(key: key, subscription: subscription)
                if isRootLifetimeCurrent(rootID: key.rootID, expectedLifetimeID: key.lifetimeID) {
                    try? await reconcileWatcherServiceState(state.service, rootID: key.rootID)
                    await waitForCurrentPublisherIngress(rootIDs: [key.rootID])
                }
                throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(rootPath)
            }
            guard watcherPublisherAttachmentsByKey[key]?.subscription == subscription,
                  publisherIngressCoordinator.isPublisherIngressOpen(subscription)
            else {
                continue
            }
            return
        }
    }

    func recoverWrappedWatcherService(
        rootID: UUID,
        expectedLifetimeID: UUID,
        rootPath: String,
        failedService: FileSystemService
    ) async throws {
        try Task.checkCancellation()
        guard let state = rootStatesByID[rootID],
              state.lifetimeID == expectedLifetimeID,
              state.root.standardizedFullPath == rootPath,
              state.service === failedService,
              hasAggregateWatcherDemand(rootID: rootID, lifetimeID: expectedLifetimeID)
        else {
            throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(rootPath)
        }
        let configuration = await failedService.watcherConfigurationForRootRecovery()
        try Task.checkCancellation()
        guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID),
              rootStatesByID[rootID]?.service === failedService,
              hasAggregateWatcherDemand(rootID: rootID, lifetimeID: expectedLifetimeID)
        else {
            throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(rootPath)
        }
        let initialManagedOnlyIgnoredFilePaths = managedOnlyIgnoredFilePathsForRecovery(state: state)
        #if DEBUG
            if let wrappedWatcherRecoveryDidSnapshotManagedOnlyIgnoredFilePathsHandler {
                await wrappedWatcherRecoveryDidSnapshotManagedOnlyIgnoredFilePathsHandler(rootID)
            }
        #endif

        // The old service has an invalid continuation. Stop it before rebuilding;
        // the replacement below receives its own FSEvents journal cut.
        await failedService.stopWatchingForChanges()
        try Task.checkCancellation()

        let replacement = try await fileSystemFactory(
            path: rootPath,
            respectRepoIgnore: configuration.respectRepoIgnore,
            respectCursorignore: configuration.respectCursorignore,
            skipSymlinks: configuration.skipSymlinks,
            enableHierarchicalIgnores: configuration.enableHierarchicalIgnores
        )
        #if DEBUG
            if let watcherActivationFailurePointForNewServicesForTesting {
                await replacement.setWatcherActivationFailureForTesting(
                    watcherActivationFailurePointForNewServicesForTesting
                )
            }
        #endif
        await replacement.restoreExplicitlyManagedIgnoredFilePathsForRecovery(
            initialManagedOnlyIgnoredFilePaths
        )

        let rootURL = URL(fileURLWithPath: rootPath).standardizedFileURL
        var actualFolderPaths = Set<String>()
        var actualFilePaths = Set<String>()
        do {
            for try await event in await replacement.loadContentsInChunks(of: rootURL) {
                try Task.checkCancellation()
                guard case let .preparedItems(chunk) = event else { continue }
                actualFolderPaths.formUnion(
                    chunk.folders
                        .map { StandardizedPath.relative($0.relativePath) }
                        .filter { !$0.isEmpty }
                )
                actualFilePaths.formUnion(
                    chunk.files
                        .map { StandardizedPath.relative($0.relativePath) }
                        .filter { !$0.isEmpty }
                )
            }
        } catch {
            await replacement.stopWatchingForChanges()
            throw error
        }
        try Task.checkCancellation()

        guard let currentState = rootStatesByID[rootID],
              currentState.lifetimeID == expectedLifetimeID,
              currentState.root.standardizedFullPath == rootPath,
              currentState.service === failedService,
              hasAggregateWatcherDemand(rootID: rootID, lifetimeID: expectedLifetimeID)
        else {
            await replacement.stopWatchingForChanges()
            throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(rootPath)
        }

        let latestManagedOnlyIgnoredFilePaths = managedOnlyIgnoredFilePathsForRecovery(state: currentState)
        let recoveryDeltas = wrappedWatcherRecoveryDeltas(
            state: currentState,
            actualFolderPaths: actualFolderPaths,
            actualFilePaths: actualFilePaths
        )
        var replacementState = currentState
        replacementState.service = replacement
        rootStatesByID[rootID] = replacementState
        publishCodemapRootStatusesIfChanged()

        do {
            #if DEBUG
                if let wrappedWatcherRecoveryWillRestoreLatestManagedOnlyIgnoredFilePathsHandler {
                    await wrappedWatcherRecoveryWillRestoreLatestManagedOnlyIgnoredFilePathsHandler(rootID)
                }
            #endif
            try Task.checkCancellation()
            await replacement.restoreExplicitlyManagedIgnoredFilePathsForRecovery(
                latestManagedOnlyIgnoredFilePaths
            )
            try Task.checkCancellation()
            await invalidateRetainedSearchContentForRecoveryUncertainty(rootID: rootID)
            await handleObservedFileSystemDeltas(
                recoveryDeltas,
                root: currentState.root,
                expectedLifetimeID: expectedLifetimeID,
                requiresFullResync: true
            )
            try Task.checkCancellation()
        } catch {
            await replacement.stopWatchingForChanges()
            throw error
        }
        guard let committedState = rootStatesByID[rootID],
              committedState.lifetimeID == expectedLifetimeID,
              committedState.service === replacement,
              hasAggregateWatcherDemand(rootID: rootID, lifetimeID: expectedLifetimeID)
        else {
            await replacement.stopWatchingForChanges()
            throw WorkspaceSessionWorktreeOwnershipError.unavailableRoot(rootPath)
        }
    }

    func managedOnlyIgnoredFilePathsForRecovery(state: RootState) -> Set<String> {
        Set(state.fileIDsByRelativePath.compactMap { relativePath, fileID in
            managedOnlyFileIDs.contains(fileID) ? relativePath : nil
        })
    }

    func wrappedWatcherRecoveryDeltas(
        state: RootState,
        actualFolderPaths: Set<String>,
        actualFilePaths: Set<String>
    ) -> [FileSystemDelta] {
        let currentFolderPaths = Set(state.folderIDsByRelativePath.keys.filter { !$0.isEmpty })
        let currentFilePaths = Set(state.fileIDsByRelativePath.keys.filter { !$0.isEmpty })
        let discoverableFolderPaths = Set(
            currentFolderPaths.filter { path in
                guard let folderID = state.folderIDsByRelativePath[path] else { return false }
                return isDiscoverableFolderID(folderID)
            }
        )
        let discoverableFilePaths = Set(
            currentFilePaths.filter { path in
                guard let fileID = state.fileIDsByRelativePath[path] else { return false }
                return isDiscoverableFileID(fileID)
            }
        )

        let removedFolderPaths = discoverableFolderPaths
            .subtracting(actualFolderPaths)
            .union(currentFolderPaths.filter { actualFilePaths.contains($0) })
        let removedFilePaths = discoverableFilePaths
            .subtracting(actualFilePaths)
            .union(currentFilePaths.filter { actualFolderPaths.contains($0) })
        let addedFolderPaths = actualFolderPaths
            .subtracting(currentFolderPaths)
            .union(actualFolderPaths.intersection(currentFilePaths))
        let addedFilePaths = actualFilePaths
            .subtracting(currentFilePaths)
            .union(actualFilePaths.intersection(currentFolderPaths))

        func pathDepth(_ path: String) -> Int {
            path.split(separator: "/").count
        }

        var deltas: [FileSystemDelta] = []
        deltas.append(contentsOf: removedFolderPaths.sorted {
            if pathDepth($0) == pathDepth($1) { return $0 > $1 }
            return pathDepth($0) > pathDepth($1)
        }.map { .folderRemoved($0) })
        deltas.append(contentsOf: removedFilePaths.sorted().map { .fileRemoved($0) })
        deltas.append(contentsOf: addedFolderPaths.sorted {
            if pathDepth($0) == pathDepth($1) { return $0 < $1 }
            return pathDepth($0) < pathDepth($1)
        }.map { .folderAdded($0) })
        deltas.append(contentsOf: addedFilePaths.sorted().map { .fileAdded($0) })
        return deltas
    }

    func attachPublisherIngress(
        state: RootState,
        key: WatcherInfrastructureKey
    ) async throws -> WorkspaceFileSystemIngressCoordinator.Subscription? {
        guard isRootLifetimeCurrent(rootID: key.rootID, expectedLifetimeID: key.lifetimeID) else { return nil }
        let root = state.root
        let diagnosticRootToken = state.service.diagnosticRootToken
        let publisherIngressCoordinator = publisherIngressCoordinator
        let subscription = publisherIngressCoordinator.openPublisherIngress(rootID: key.rootID) { [weak self] publication, publicationCorrelation in
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceIngress.storeSinkBegan,
                correlation: publicationCorrelation,
                EditFlowPerf.Dimensions(
                    changeCount: publication.deltas.count,
                    rootToken: diagnosticRootToken.uuidString,
                    ingressSequence: publication.watcherAcceptedWatermark?.rawValue,
                    barrierSequence: publication.servicePublicationSequence
                )
            )
            await self?.handleObservedPublisherFileSystemPublication(
                publication,
                root: root,
                expectedLifetimeID: key.lifetimeID,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken
            )
        }
        #if DEBUG
            if let watcherPublisherIngressDidOpenHandler {
                await watcherPublisherIngressDidOpenHandler(key.rootID, key.lifetimeID)
            }
        #endif
        let publisher = await state.service.publisherForChanges()
        guard isRootLifetimeCurrent(rootID: key.rootID, expectedLifetimeID: key.lifetimeID),
              publisherIngressCoordinator.isPublisherIngressOpen(subscription)
        else {
            publisherIngressCoordinator.closePublisherIngress(subscription)
            return nil
        }
        let cancellable = publisher.sink { publication in
            #if DEBUG || EDIT_FLOW_PERF
                let publicationCorrelation = EditFlowPerf.currentFileSystemPublicationCorrelation
            #else
                let publicationCorrelation: EditFlowPerf.LifecycleCorrelation? = nil
            #endif
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.WorkspaceIngress.storeSinkScheduled,
                correlation: publicationCorrelation,
                EditFlowPerf.Dimensions(
                    changeCount: publication.deltas.count,
                    rootToken: diagnosticRootToken.uuidString,
                    ingressSequence: publication.watcherAcceptedWatermark?.rawValue,
                    barrierSequence: publication.servicePublicationSequence
                )
            )
            publisherIngressCoordinator.accept(
                subscription,
                publication: publication,
                lifecycleCorrelation: publicationCorrelation
            )
        }
        guard isRootLifetimeCurrent(rootID: key.rootID, expectedLifetimeID: key.lifetimeID),
              publisherIngressCoordinator.isPublisherIngressOpen(subscription)
        else {
            cancellable.cancel()
            publisherIngressCoordinator.closePublisherIngress(subscription)
            return nil
        }
        watcherPublisherAttachmentsByKey[key] = WatcherPublisherAttachment(
            subscription: subscription,
            cancellable: cancellable
        )
        let service = state.service
        service.fseventRecoverySignal.install { [weak self, weak service] in
            guard let service else { return }
            Task { [weak self, weak service] in
                guard let self, let service else { return }
                await recoverActiveWatcherIfNeeded(
                    rootID: key.rootID,
                    expectedLifetimeID: key.lifetimeID,
                    service: service
                )
            }
        }
        return subscription
    }

    /// Opens canonical publisher ingress before subscribing to the hidden
    /// service, preserving the same sink-boundary ordering as published roots.
    func attachPendingSeededRootPublisherIngress(
        pendingID: WorkspacePendingSeededRootID
    ) async throws -> WatcherPublisherAttachment {
        guard let pending = pendingSeededRootsByID[pendingID] else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }
        let rootID = pending.state.root.id
        let lifetimeID = pending.state.lifetimeID
        let coordinator = publisherIngressCoordinator
        let subscription = coordinator.openPublisherIngress(rootID: rootID) { [weak self] publication, _ in
            await self?.handlePendingSeededRootPublication(
                publication,
                pendingID: pendingID,
                expectedRootID: rootID,
                expectedLifetimeID: lifetimeID
            )
        }
        let publisher = await pending.state.service.publisherForChanges()
        guard let current = pendingSeededRootsByID[pendingID],
              current.state.root.id == rootID,
              current.state.lifetimeID == lifetimeID,
              coordinator.isPublisherIngressOpen(subscription)
        else {
            coordinator.closePublisherIngress(subscription)
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }
        let cancellable = publisher.sink { publication in
            coordinator.accept(
                subscription,
                publication: publication,
                lifecycleCorrelation: nil
            )
        }
        guard let current = pendingSeededRootsByID[pendingID],
              current.state.root.id == rootID,
              current.state.lifetimeID == lifetimeID,
              coordinator.isPublisherIngressOpen(subscription)
        else {
            cancellable.cancel()
            coordinator.closePublisherIngress(subscription)
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }
        let service = pending.state.service
        service.fseventRecoverySignal.install { [weak self, weak service] in
            guard let self, let service else { return }
            Task { [weak self, weak service] in
                guard let self, let service else { return }
                await recoverActiveWatcherIfNeeded(
                    rootID: rootID,
                    expectedLifetimeID: lifetimeID,
                    service: service
                )
            }
        }
        return WatcherPublisherAttachment(subscription: subscription, cancellable: cancellable)
    }

    func handlePendingSeededRootPublication(
        _ publication: FileSystemDeltaPublication,
        pendingID: WorkspacePendingSeededRootID,
        expectedRootID: UUID,
        expectedLifetimeID: UUID
    ) {
        guard var pending = pendingSeededRootsByID[pendingID],
              pending.state.root.id == expectedRootID,
              pending.state.lifetimeID == expectedLifetimeID,
              pending.terminalFallbackReason == nil
        else { return }

        guard case .replaying = pending.phase else {
            if pending.phase == .readyForCommit {
                pending.terminalFallbackReason = .serviceIngressGenerationChanged
                pendingSeededRootsByID[pendingID] = pending
            }
            return
        }

        let expectedSequence = pending.lastAppliedServicePublicationSequence &+ 1
        guard publication.servicePublicationSequence == expectedSequence else {
            pending.terminalFallbackReason = .pendingIngressSequenceGap
            pendingSeededRootsByID[pendingID] = pending
            return
        }
        guard !publication.requiresFullResync,
              publication.source == .watcher || publication.source == .watcherBarrierNoop ||
              publication.source == .authorityTargetedReconcile
        else {
            pending.terminalFallbackReason = switch publication.source {
            case .overflowRootRescan: .watcherOverflow
            case .recoveryFullResync: .watcherRecoveryUncertain
            case .watcher, .watcherBarrierNoop, .syntheticMutation, .authorityTargetedReconcile: .watcherDrop
            }
            pendingSeededRootsByID[pendingID] = pending
            return
        }

        pending.lastAppliedServicePublicationSequence = publication.servicePublicationSequence
        if let watermark = publication.watcherAcceptedWatermark {
            guard watermark >= pending.lastAppliedWatcherWatermark else {
                pending.terminalFallbackReason = .pendingIngressSequenceGap
                pendingSeededRootsByID[pendingID] = pending
                return
            }
            pending.lastAppliedWatcherWatermark = watermark
        }
        pendingSeededRootsByID[pendingID] = pending
    }

    func removeWatcherPublisherAttachment(
        key: WatcherInfrastructureKey,
        subscription: WorkspaceFileSystemIngressCoordinator.Subscription
    ) {
        if watcherPublisherAttachmentsByKey[key]?.subscription == subscription {
            rootStatesByID[key.rootID]?.service.fseventRecoverySignal.clear()
            watcherPublisherAttachmentsByKey.removeValue(forKey: key)?.cancellable.cancel()
        }
        publisherIngressCoordinator.closePublisherIngress(subscription)
    }

    #if DEBUG
        func attachPublisherIngressWithoutStartingWatcherForTesting(rootID: UUID) async throws -> Bool {
            let state = try state(for: rootID)
            let key = WatcherInfrastructureKey(rootID: rootID, lifetimeID: state.lifetimeID)
            if let attachment = watcherPublisherAttachmentsByKey[key],
               publisherIngressCoordinator.isPublisherIngressOpen(attachment.subscription)
            {
                return true
            }
            return try await attachPublisherIngress(state: state, key: key) != nil
        }
    #endif

    func stopWatchingRoot(id rootID: UUID) async {
        if let state = rootStatesByID[rootID] {
            let key = WatcherInfrastructureKey(rootID: rootID, lifetimeID: state.lifetimeID)
            explicitWatcherDemandGenerationByKey[key, default: 0] &+= 1
        }
        explicitWatcherDemandRootIDs.remove(rootID)
        try? await reconcileAggregateWatcherDemand(rootID: rootID)
    }

    package func nextSessionWorktreeOwnershipGeneration(ownerID: UUID) -> UInt64 {
        (latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] ?? 0) &+ 1
    }

    func pendingSeededRootIsCurrent(
        _ pendingID: WorkspacePendingSeededRootID,
        token: WorkspaceSessionWorktreeOwnershipToken,
        standardizedPath: String,
        expectedPhase: WorkspacePendingSeededRootPhase? = nil
    ) -> Bool {
        guard latestSessionWorktreeOwnershipGenerationByOwnerID[token.ownerID] == token.generation,
              let record = sessionWorktreeOwnershipRecordsByToken[token],
              record.pendingSeededRootIDs.contains(pendingID),
              sessionWorktreeReservedPathsByToken[token]?.contains(standardizedPath) == true,
              pendingSeededRootIDsByStandardizedPath[standardizedPath] == pendingID,
              let pending = pendingSeededRootsByID[pendingID],
              pending.token == token,
              pending.standardizedPath == standardizedPath
        else { return false }
        return expectedPhase == nil || pending.phase == expectedPhase
    }

    func requirePendingSeededRootCurrent(
        _ pendingID: WorkspacePendingSeededRootID,
        token: WorkspaceSessionWorktreeOwnershipToken,
        standardizedPath: String,
        expectedPhase: WorkspacePendingSeededRootPhase? = nil
    ) throws {
        guard pendingSeededRootIsCurrent(
            pendingID,
            token: token,
            standardizedPath: standardizedPath,
            expectedPhase: expectedPhase
        ) else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }
    }

    func installValidatedPendingAuthorityFence(
        _ candidate: GitWorkspacePendingInitializationAuthorityFence,
        pendingID: WorkspacePendingSeededRootID,
        token: WorkspaceSessionWorktreeOwnershipToken,
        standardizedPath: String,
        expectedPhase: WorkspacePendingSeededRootPhase
    ) async throws {
        guard await workspaceStateAuthority.pendingInitializationAuthorityFenceIsCurrent(candidate) else {
            throw GitWorkspaceAuthorityUnavailableReason.superseded
        }
        try requirePendingSeededRootCurrent(
            pendingID,
            token: token,
            standardizedPath: standardizedPath,
            expectedPhase: expectedPhase
        )
        guard workspaceStateAuthority
            .pendingInitializationAuthorityFenceIsSynchronouslyCurrent(candidate),
            var pending = pendingSeededRootsByID[pendingID],
            pending.authorityInvalidationGeneration <= candidate.lease.invalidationGeneration,
            pending.authorityAcceptedMetadataWatermark <= candidate.acceptedMetadataWatermark,
            pending.authorityMutationDepth == 0,
            pending.terminalFallbackReason == nil
        else {
            throw GitWorkspaceAuthorityUnavailableReason.superseded
        }
        pending.authorityFence = candidate
        pending.authorityInvalidationGeneration = candidate.lease.invalidationGeneration
        pending.authorityAcceptedMetadataWatermark = candidate.acceptedMetadataWatermark
        pendingSeededRootsByID[pendingID] = pending
    }

    func preparePendingSeededRoot(
        token: WorkspaceSessionWorktreeOwnershipToken,
        bindingFingerprint: String,
        standardizedPath: String,
        hint: WorkspaceRootMaterializationHint,
        startupContext: WorktreeStartupContext
    ) async throws -> PendingSeededRootAttempt {
        guard hint.creationReceipt.witnessCoverage.endEventID > 0 else {
            WorkspaceContextStartupInstrumentation.recordSeedReceiptJournalCut(present: false)
            return .fallback(.witnessGap)
        }
        WorkspaceContextStartupInstrumentation.recordSeedReceiptJournalCut(present: true)
        try Task.checkCancellation()
        guard latestSessionWorktreeOwnershipGenerationByOwnerID[token.ownerID] == token.generation,
              sessionWorktreeReservedPathsByToken[token]?.contains(standardizedPath) == true,
              pendingSeededRootIDsByStandardizedPath[standardizedPath] == nil,
              rootIDsByStandardizedPath[standardizedPath] == nil
        else { throw WorkspaceSessionWorktreeOwnershipError.staleUpdate }

        let service: FileSystemService
        do {
            service = try await fileSystemFactory(
                path: standardizedPath,
                respectRepoIgnore: true,
                respectCursorignore: true,
                skipSymlinks: true,
                enableHierarchicalIgnores: true
            )
        } catch {
            return .fallback(.watcherActivationFailure)
        }
        try Task.checkCancellation()
        guard latestSessionWorktreeOwnershipGenerationByOwnerID[token.ownerID] == token.generation,
              sessionWorktreeReservedPathsByToken[token]?.contains(standardizedPath) == true
        else { throw WorkspaceSessionWorktreeOwnershipError.staleUpdate }
        #if DEBUG
            if let watcherActivationFailurePointForNewServicesForTesting {
                await service.setWatcherActivationFailureForTesting(
                    watcherActivationFailurePointForNewServicesForTesting
                )
            }
            await service.setSeededPublicationActivationFailureForTesting(
                seededPublicationActivationShouldFailForTesting
            )
        #endif

        let topology = try makePendingSeededRootTopology(
            standardizedPath: standardizedPath,
            service: service
        )
        let pendingID = WorkspacePendingSeededRootID()
        let initializationID = FileSystemSeedInitializationID()
        let loadConfiguration = RootLoadConfiguration(
            kind: .sessionWorktree,
            gitignorePolicyIdentity: .current,
            respectRepoIgnore: true,
            respectCursorignore: true,
            skipSymlinks: true,
            enableHierarchicalIgnores: true
        )
        pendingSeededRootsByID[pendingID] = PendingSeededRoot(
            id: pendingID,
            token: token,
            bindingFingerprint: bindingFingerprint,
            standardizedPath: standardizedPath,
            initializationID: initializationID,
            loadConfiguration: loadConfiguration,
            startupContext: startupContext,
            phase: .reserved,
            state: topology.state,
            indexes: topology.indexes,
            captureIdentity: nil,
            authorityFence: nil,
            authorityInvalidationGeneration: 0,
            authorityAcceptedMetadataWatermark: 0,
            authorityMutationDepth: 0,
            snapshot: nil,
            targetPlanHandle: nil,
            authorityClaim: nil,
            attachment: nil,
            preparedShard: nil,
            lastAppliedServicePublicationSequence: 0,
            lastAppliedWatcherWatermark: .zero,
            activationProof: nil,
            terminalFallbackReason: nil
        )
        pendingSeededRootIDsByStandardizedPath[standardizedPath] = pendingID
        try registerPendingSessionWorktreeRoot(
            pendingID,
            standardizedPath: standardizedPath,
            token: token,
            bindingFingerprint: bindingFingerprint
        )

        do {
            let attachment = try await attachPendingSeededRootPublisherIngress(pendingID: pendingID)
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .reserved
            )
            pendingSeededRootsByID[pendingID]?.attachment = attachment

            await ensureSeededAuthorityInvalidationListener()
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .reserved
            )

            let journalCut = FileSystemSeedReplayJournalCut(
                fseventID: FSEventStreamEventId(hint.creationReceipt.witnessCoverage.endEventID)
            )
            let capture = try await service.startWatchingForSeedPreparation(
                since: journalCut,
                initializationID: initializationID
            )
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .reserved
            )
            pendingSeededRootsByID[pendingID]?.captureIdentity = capture
            pendingSeededRootsByID[pendingID]?.lastAppliedWatcherWatermark = capture.initialAcceptedWatermark
            pendingSeededRootsByID[pendingID]?.phase = .watcherCapturing
            WorkspaceContextStartupInstrumentation.record(
                .seedWatcherAttached,
                context: startupContext,
                route: .diffSeedServing
            )

            pendingSeededRootsByID[pendingID]?.phase = .planning
            let planningOutcome = await rootSeedPlanner.planForServing(hint: hint, service: service)
            try Task.checkCancellation()
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .planning
            )
            let planHandle: WorkspaceRootTargetSeedPlanHandle
            let authorityClaim: WorkspaceRootSeedServingAuthorityClaim
            let authorityFence: GitWorkspacePendingInitializationAuthorityFence
            switch planningOutcome {
            case let .fallback(reason):
                await fallBackPendingSeededRoot(
                    pendingID,
                    reason: reason,
                    startupContext: startupContext
                )
                return .fallback(reason)
            case let .planned(handle, claim):
                planHandle = handle
                authorityClaim = claim
                guard let fence = await claim.authorityFence() else {
                    await fallBackPendingSeededRoot(
                        pendingID,
                        reason: .authorityUnstable,
                        startupContext: startupContext
                    )
                    return .fallback(.authorityUnstable)
                }
                // Record the coordinator claim before the awaited fence
                // validation can publish its non-owning fence value into
                // pending state. Abort cleanup must never mistake that shared
                // value for a store-owned lease.
                pendingSeededRootsByID[pendingID]?.authorityClaim = claim
                let validatedFence = try await claim.validatePendingAuthorityFence(
                    replacing: fence
                )
                authorityFence = validatedFence
                try await installValidatedPendingAuthorityFence(
                    validatedFence,
                    pendingID: pendingID,
                    token: token,
                    standardizedPath: standardizedPath,
                    expectedPhase: .planning
                )
            }

            let snapshot = planHandle.snapshot
            guard snapshot.compatibilityKey == hint.creationReceipt.parentCompatibilityKey else {
                await fallBackPendingSeededRoot(
                    pendingID,
                    reason: .compatibilityMismatch,
                    startupContext: startupContext
                )
                return .fallback(.compatibilityMismatch)
            }
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .planning
            )
            pendingSeededRootsByID[pendingID]?.snapshot = snapshot
            pendingSeededRootsByID[pendingID]?.targetPlanHandle = planHandle

            let inventory = try await service.prepareSeededInventory(
                planHandle: planHandle,
                initializationID: initializationID
            )
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .planning
            )
            try await service.installSeededInventory(inventory)
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .planning
            )
            pendingSeededRootsByID[pendingID]?.phase = .seedInstalled

            let replayCut = try await service.captureSeedReplayAcceptedWatermark(
                initializationID: initializationID
            )
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .seedInstalled
            )
            pendingSeededRootsByID[pendingID]?.phase = .replaying(replayCut)
            let replay = try await service.flushSeedReplay(
                through: replayCut,
                initializationID: initializationID
            )
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .replaying(replayCut)
            )
            await publisherIngressCoordinator.waitUntilApplied(
                rootID: topology.state.root.id,
                servicePublicationSequence: replay.finalServicePublicationSequence
            )
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .replaying(replayCut)
            )
            guard let reconciled = pendingSeededRootsByID[pendingID],
                  reconciled.terminalFallbackReason == nil,
                  reconciled.lastAppliedServicePublicationSequence == replay.finalServicePublicationSequence,
                  reconciled.lastAppliedWatcherWatermark >= replay.requestedAcceptedWatermark
            else {
                let reason = pendingSeededRootsByID[pendingID]?.terminalFallbackReason
                    ?? .pendingIngressSequenceGap
                await fallBackPendingSeededRoot(
                    pendingID,
                    reason: reason,
                    startupContext: startupContext
                )
                return .fallback(reason)
            }
            guard !replay.ignoreControlPathsChanged else {
                await fallBackPendingSeededRoot(
                    pendingID,
                    reason: .changedIgnoreAuthority,
                    startupContext: startupContext
                )
                return .fallback(.changedIgnoreAuthority)
            }
            WorkspaceContextStartupInstrumentation.record(
                .seedReplayFenced,
                context: startupContext,
                route: .diffSeedServing
            )
            WorkspaceContextStartupInstrumentation.recordSeedReplay(
                acceptedPayloadCount: replay.acceptedPayloadCount,
                acceptedEventCount: replay.acceptedEventCount,
                initializationWatermarkDelta: Int(
                    replay.requestedAcceptedWatermark.rawValue
                        &- capture.initialAcceptedWatermark.rawValue
                ),
                serviceSequenceDelta: Int(replay.finalServicePublicationSequence),
                changedPathCount: replay.changedRelativePaths.count
            )

            let validatedFence = try await authorityClaim.validatePendingAuthorityFence(
                replacing: authorityFence
            )
            try await installValidatedPendingAuthorityFence(
                validatedFence,
                pendingID: pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .replaying(replayCut)
            )
            WorkspaceContextStartupInstrumentation.recordSeedMetadataRevalidation(
                used: validatedFence.revalidationUsed
            )
            try requirePendingSeededRootCurrent(
                pendingID,
                token: token,
                standardizedPath: standardizedPath,
                expectedPhase: .replaying(replayCut)
            )

            pendingSeededRootsByID[pendingID]?.phase = .preparingShard
            let finalTopology = try makePendingSeededRootTopology(
                standardizedPath: standardizedPath,
                service: service,
                inventorySnapshot: replay.inventorySnapshot,
                root: topology.state.root,
                lifetimeID: topology.state.lifetimeID
            )
            let components = buildPendingCatalogComponents(
                root: finalTopology.state.root,
                indexes: finalTopology.indexes
            )
            let key = RootCatalogShardKey(
                canonicalConfigurationIdentity: RootCatalogCanonicalConfigurationIdentity(
                    canonicalPath: standardizedPath,
                    loadConfiguration: loadConfiguration
                ),
                rootID: finalTopology.state.root.id,
                lifetimeID: finalTopology.state.lifetimeID,
                // The atomic root publication performs exactly one catalog
                // invalidation after installing the private shard.
                topologyGeneration: 1
            )
            let indexIdentity = WorkspaceSearchRootPathIndexIdentity(
                rootID: key.rootID,
                lifetimeID: key.lifetimeID,
                topologyGeneration: key.topologyGeneration
            )
            #if DEBUG
                if seededShardPreparationShouldFailForTesting {
                    await fallBackPendingSeededRoot(
                        pendingID,
                        reason: .seededShardPreparationFailure,
                        startupContext: startupContext
                    )
                    return .fallback(.seededShardPreparationFailure)
                }
            #endif
            guard let projected = WorkspaceProjectedPathSearchIndex(
                snapshot: snapshot,
                planHandle: planHandle,
                additionalChangedRelativePaths: replay.changedRelativePaths,
                root: finalTopology.state.root,
                authoritativeEntries: components.entries
            ) else {
                await fallBackPendingSeededRoot(
                    pendingID,
                    reason: .seededShardPreparationFailure,
                    startupContext: startupContext
                )
                return .fallback(.seededShardPreparationFailure)
            }
            let pathIndex = WorkspaceSearchRootPathIndex(
                identity: indexIdentity,
                rootPath: finalTopology.state.root.standardizedFullPath,
                entries: components.entries,
                projectedIndex: projected
            )
            let shard = RootCatalogShard(
                key: key,
                root: finalTopology.state.root,
                files: components.files,
                folders: components.folders,
                entries: components.entries,
                pathSearchIndex: pathIndex,
                appliedIndexGeneration: 0
            )
            guard var ready = pendingSeededRootsByID[pendingID],
                  ready.phase == .preparingShard,
                  ready.state.root.id == topology.state.root.id,
                  ready.state.lifetimeID == topology.state.lifetimeID
            else { throw WorkspaceSessionWorktreeOwnershipError.staleUpdate }

            ready.state = finalTopology.state
            ready.indexes = finalTopology.indexes
            ready.targetPlanHandle = nil
            ready.preparedShard = shard
            ready.phase = .readyForCommit
            pendingSeededRootsByID[pendingID] = ready
            WorkspaceContextStartupInstrumentation.recordSeedProjectedPreparation(
                baseEntryCount: projected.baseEntryCount,
                overlayEntryCount: projected.overlayEntryCount,
                tombstoneCount: projected.tombstoneCount
            )
            WorkspaceContextStartupInstrumentation.record(
                .seedReadyForCommit,
                context: startupContext,
                route: .diffSeedServing
            )
            #if DEBUG
                if let pendingSeededRootDidBecomeReadyHandler {
                    await pendingSeededRootDidBecomeReadyHandler(standardizedPath)
                    try requirePendingSeededRootCurrent(
                        pendingID,
                        token: token,
                        standardizedPath: standardizedPath,
                        expectedPhase: .readyForCommit
                    )
                }
            #endif
            return .prepared(WorkspacePendingSeededRootPreparation(id: pendingID))
        } catch is CancellationError {
            await abortPendingSeededRoots([pendingID])
            throw CancellationError()
        } catch let error as WorkspaceSessionWorktreeOwnershipError {
            await abortPendingSeededRoots([pendingID])
            throw error
        } catch let error as FileSystemWatcherActivationError {
            await fallBackPendingSeededRoot(
                pendingID,
                reason: .watcherActivationFailure,
                startupContext: startupContext
            )
            _ = error
            return .fallback(.watcherActivationFailure)
        } catch let error as FileSystemSeedReplayError {
            let reason: WorkspaceRootSeedFallbackReason = switch error {
            case .mailboxOverflow: .watcherOverflow
            case .unsafeEventFlags: .watcherDrop
            case .recoveryRequired, .fullResyncRequired: .watcherRecoveryUncertain
            case .acceptedWatermarkGap, .requestedWatermarkNotPublished,
                 .watcherIngressChanged, .watcherNotActive,
                 .requestedWatermarkPredatesCapture, .requestedWatermarkNotYetAccepted:
                .pendingIngressSequenceGap
            case .invalidJournalCut: .witnessGap
            case .watcherActivationTimedOut: .watcherActivationFailure
            case .watcherAlreadyActive, .initializationAlreadyActive,
                 .initializationNotCurrent, .inventoryNotInstalled,
                 .invalidSeedInventoryPath, .replayAlreadyCompleted:
                .serviceIngressGenerationChanged
            }
            await fallBackPendingSeededRoot(
                pendingID,
                reason: reason,
                startupContext: startupContext
            )
            return .fallback(reason)
        } catch {
            await fallBackPendingSeededRoot(
                pendingID,
                reason: .authorityUnstable,
                startupContext: startupContext
            )
            return .fallback(.authorityUnstable)
        }
    }

    func ensureSeededAuthorityInvalidationListener() async {
        guard seededAuthorityInvalidationListenerTask == nil else { return }
        let events = await workspaceStateAuthority.invalidationEvents()
        guard seededAuthorityInvalidationListenerTask == nil else { return }
        seededAuthorityInvalidationListenerTask = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { break }
                await self?.handleRepositoryExcludeInvalidation(event)
                await self?.handleSeededAuthorityInvalidation(event)
            }
        }
    }

    /// Ordinary loaded roots share the existing Git metadata owner with seeded worktrees.
    /// In particular, a linked worktree's info/exclude lives outside its watched source root.
    func repositoryExcludeLayout(for state: RootState) throws -> GitRepositoryLayout? {
        guard case let .gitRoot(prefix) = state.service.ignoreRulePolicy else { return nil }
        var repositoryRoot = URL(fileURLWithPath: state.root.standardizedFullPath)
            .resolvingSymlinksInPath().standardizedFileURL
        for _ in prefix.value.split(separator: "/") {
            repositoryRoot.deleteLastPathComponent()
        }
        guard let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repositoryRoot) else {
            throw IgnoreRulePolicyResolutionError.ambiguousGitTopology
        }
        return layout
    }

    func observeRepositoryExcludes(rootID: UUID) async throws {
        guard let state = rootStatesByID[rootID],
              let layout = try repositoryExcludeLayout(for: state)
        else { return }
        if repositoryExcludeObservations[rootID]?.lifetimeID == state.lifetimeID {
            try await reconcileRepositoryExcludes(rootID: rootID, lifetimeID: state.lifetimeID)
            return
        }
        await ensureSeededAuthorityInvalidationListener()
        let token = try await workspaceStateAuthority.retainMetadataObservation(for: layout)
        let appliedDigest = await state.service.repositoryExcludeDigest
        guard rootStatesByID[rootID]?.lifetimeID == state.lifetimeID, !Task.isCancelled else {
            await workspaceStateAuthority.releaseMetadataObservation(token)
            throw CancellationError()
        }
        let key = GitWorkspaceAuthorityRepositoryKey(layout: layout)
        repositoryExcludeObservations[rootID] = RepositoryExcludeObservation(
            lifetimeID: state.lifetimeID,
            repositoryKey: key,
            token: token,
            appliedDigest: appliedDigest
        )
        repositoryExcludeRootsByRepository[key, default: []].insert(rootID)
        // Observation precedes this check, closing the initial crawl-to-watch gap without
        // rescanning an unchanged root each time it is loaded.
        try await reconcileRepositoryExcludes(rootID: rootID, lifetimeID: state.lifetimeID)
    }

    func rebindRepositoryExcludeObservation(
        rootID: UUID,
        lifetimeID: UUID,
        layout: GitRepositoryLayout
    ) async throws {
        guard let previous = repositoryExcludeObservations[rootID], previous.lifetimeID == lifetimeID else {
            throw CancellationError()
        }
        let key = GitWorkspaceAuthorityRepositoryKey(layout: layout)
        guard previous.repositoryKey != key else { return }
        let token = try await workspaceStateAuthority.retainMetadataObservation(for: layout)
        guard rootStatesByID[rootID]?.lifetimeID == lifetimeID,
              repositoryExcludeObservations[rootID]?.token == previous.token,
              !Task.isCancelled
        else {
            await workspaceStateAuthority.releaseMetadataObservation(token)
            throw CancellationError()
        }
        repositoryExcludeRootsByRepository[previous.repositoryKey]?.remove(rootID)
        if repositoryExcludeRootsByRepository[previous.repositoryKey]?.isEmpty == true {
            repositoryExcludeRootsByRepository.removeValue(forKey: previous.repositoryKey)
        }
        repositoryExcludeRootsByRepository[key, default: []].insert(rootID)
        repositoryExcludeObservations[rootID] = RepositoryExcludeObservation(
            lifetimeID: lifetimeID,
            repositoryKey: key,
            token: token,
            appliedDigest: previous.appliedDigest,
            invalidationGeneration: previous.invalidationGeneration &+ 1,
            isBlocked: previous.isBlocked
        )
        await workspaceStateAuthority.releaseMetadataObservation(previous.token)
    }

    func handleRepositoryExcludeInvalidation(_ event: GitWorkspaceAuthorityInvalidationEvent) {
        guard case let .metadata(kinds) = event.kind,
              !kinds.isDisjoint(with: [.ignoreAuthority, .dotGit, .monitorGap])
        else { return }
        for rootID in repositoryExcludeRootsByRepository[event.repositoryKey] ?? [] {
            guard var observation = repositoryExcludeObservations[rootID] else { continue }
            observation.invalidationGeneration &+= 1
            repositoryExcludeObservations[rootID] = observation
            repositoryExcludeDirtyRoots.insert(rootID)
            guard repositoryExcludeReconciliationTasks[rootID] == nil else { continue }
            repositoryExcludeReconciliationTasks[rootID] = Task { [weak self] in
                await self?.drainRepositoryExcludeChanges(rootID: rootID, lifetimeID: observation.lifetimeID)
            }
        }
    }

    func drainRepositoryExcludeChanges(rootID: UUID, lifetimeID: UUID) async {
        defer { repositoryExcludeReconciliationTasks.removeValue(forKey: rootID) }
        while !Task.isCancelled,
              rootStatesByID[rootID]?.lifetimeID == lifetimeID,
              repositoryExcludeDirtyRoots.remove(rootID) != nil
        {
            do {
                try await reconcileRepositoryExcludes(rootID: rootID, lifetimeID: lifetimeID)
            } catch {
                // Retry an invalidation that arrived during the failed attempt; without a
                // newer event leave the root unavailable instead of spinning on a bad control.
                if !repositoryExcludeDirtyRoots.contains(rootID) { return }
            }
        }
    }

    func setRepositoryExcludeBlocked(rootID: UUID, lifetimeID: UUID, blocked: Bool) {
        guard rootStatesByID[rootID]?.lifetimeID == lifetimeID,
              repositoryExcludeObservations[rootID]?.lifetimeID == lifetimeID,
              repositoryExcludeObservations[rootID]?.isBlocked != blocked,
              let root = rootStatesByID[rootID]?.root
        else { return }
        repositoryExcludeObservations[rootID]?.isBlocked = blocked
        invalidatePathMatchSnapshot(
            affectedRootKinds: [root.kind],
            reason: .catalogMutation,
            affectedRootIDs: [rootID]
        )
    }

    func reconcileRepositoryExcludes(rootID: UUID, lifetimeID: UUID) async throws {
        guard let state = rootStatesByID[rootID], state.lifetimeID == lifetimeID else { return }
        do {
            guard let layout = try repositoryExcludeLayout(for: state) else { return }
            try await rebindRepositoryExcludeObservation(rootID: rootID, lifetimeID: lifetimeID, layout: layout)
            let currentDigest = try await state.service.currentRepositoryExcludeDigest()
            guard let observation = repositoryExcludeObservations[rootID], observation.lifetimeID == lifetimeID else {
                throw CancellationError()
            }
            guard currentDigest != observation.appliedDigest || observation.isBlocked else { return }
            setRepositoryExcludeBlocked(rootID: rootID, lifetimeID: lifetimeID, blocked: true)
            guard let fence = await beginCodemapRootMutationFence(rootID: rootID, command: .repositoryAuthority),
                  fence.rootEpoch.rootLifetimeID == lifetimeID
            else { throw CancellationError() }
            var committed = false
            defer { finishCodemapRootMutationFence(fence, didCommitMutation: committed) }
            for _ in 0 ..< 3 {
                try Task.checkCancellation()
                guard let current = rootStatesByID[rootID], current.lifetimeID == lifetimeID,
                      let currentLayout = try repositoryExcludeLayout(for: current)
                else { throw CancellationError() }
                try await rebindRepositoryExcludeObservation(rootID: rootID, lifetimeID: lifetimeID, layout: currentLayout)
                guard let captured = repositoryExcludeObservations[rootID], captured.lifetimeID == lifetimeID else {
                    throw CancellationError()
                }
                let watermark = workspaceStateAuthority.acceptedMetadataWatermark(for: captured.repositoryKey)
                try await current.service.refreshIgnoreRules()
                let policy = await current.service.repositoryExcludePolicyRevision()
                guard let baseline = rootStatesByID[rootID], baseline.lifetimeID == lifetimeID else {
                    throw CancellationError()
                }
                let indexGeneration = appliedIndexGenerationsByRootID[rootID] ?? 0
                var publishedItems = Dictionary(
                    uniqueKeysWithValues: baseline.folderIDsByRelativePath.keys
                        .filter { !$0.isEmpty }.map { ($0, true) }
                )
                for path in baseline.fileIDsByRelativePath.keys {
                    publishedItems[path] = false
                }
                // Each attempt diffs against the published Store inventory. The service may
                // have advanced its private inventory during an earlier rejected attempt.
                let deltas = try await current.service.reconcileEntireTreeAfterRecoveryFailure(
                    publishedBaseline: publishedItems
                )
                let prepared = prepareObservedFileSystemDeltas(deltas, root: current.root)
                let applicable = await preflightPreparedIndexDeltas(
                    rootID: rootID,
                    deltas: prepared,
                    expectedLifetimeID: lifetimeID
                )
                #if DEBUG
                    if let handler = repositoryExcludeWillPublishHandlerForTesting { await handler() }
                #endif
                let policyCurrent = try await current.service.repositoryExcludePolicyIsCurrent(policy)
                let observationCurrent = await workspaceStateAuthority.metadataObservationIsCurrent(
                    captured.token,
                    for: currentLayout,
                    expectedAcceptedWatermark: watermark
                )
                guard !Task.isCancelled,
                      rootStatesByID[rootID]?.lifetimeID == lifetimeID,
                      rootStatesByID[rootID]?.service === current.service
                else { throw CancellationError() }
                guard policyCurrent, observationCurrent,
                      workspaceStateAuthority.acceptedMetadataWatermark(for: captured.repositoryKey) == watermark,
                      repositoryExcludeObservations[rootID]?.invalidationGeneration == captured.invalidationGeneration,
                      (appliedIndexGenerationsByRootID[rootID] ?? 0) == indexGeneration
                else { continue }
                // Already owns the root mutation fence: entering the ordinary path-fence
                // route would wait for the fence held by this same operation.
                repositoryExcludeObservations[rootID]?.appliedDigest = policy.digest
                setRepositoryExcludeBlocked(rootID: rootID, lifetimeID: lifetimeID, blocked: false)
                applyPreparedIndexDeltaMutations(rootID: rootID, deltas: applicable, requiresFullResync: true)
                committed = true
                for delta in deltas {
                    yieldFileSystemDeltaEvent(WorkspaceFileSystemDeltaEvent(
                        rootID: rootID,
                        rootPath: current.root.standardizedFullPath,
                        delta: delta
                    ))
                }
                return
            }
            throw RepositoryExcludeReconciliationError.unstableIgnorePolicy
        } catch {
            setRepositoryExcludeBlocked(rootID: rootID, lifetimeID: lifetimeID, blocked: true)
            throw error
        }
    }

    #if DEBUG
        func handleRepositoryExcludeInvalidationForTesting(_ event: GitWorkspaceAuthorityInvalidationEvent) {
            handleRepositoryExcludeInvalidation(event)
        }

        func waitForRepositoryExcludeReconciliationForTesting(rootID: UUID) async {
            while let task = repositoryExcludeReconciliationTasks[rootID] {
                await task.value
            }
        }

        func setRepositoryExcludeWillPublishHandlerForTesting(_ handler: (@Sendable () async -> Void)?) {
            repositoryExcludeWillPublishHandlerForTesting = handler
        }
    #endif

    func handleSeededAuthorityInvalidation(
        _ event: GitWorkspaceAuthorityInvalidationEvent
    ) {
        let affectedPendingIDs = pendingSeededRootsByID.compactMap { pendingID, pending in
            pending.authorityFence?.repositoryKey == event.repositoryKey ? pendingID : nil
        }
        for pendingID in affectedPendingIDs {
            guard var pending = pendingSeededRootsByID[pendingID] else { continue }
            pending.authorityInvalidationGeneration = max(
                pending.authorityInvalidationGeneration,
                event.invalidationGeneration
            )
            pending.authorityAcceptedMetadataWatermark = max(
                pending.authorityAcceptedMetadataWatermark,
                event.acceptedMetadataWatermark
            )
            switch event.kind {
            case .mutationBegan:
                pending.authorityMutationDepth += 1
            case .mutationCompleted:
                pending.authorityMutationDepth = max(0, pending.authorityMutationDepth - 1)
            case .metadata:
                break
            }
            pendingSeededRootsByID[pendingID] = pending
        }

        let affectedRootIDs = publishedSeededAuthorityFencesByRootID.compactMap { rootID, fence in
            fence.repositoryKey == event.repositoryKey ? rootID : nil
        }
        for rootID in affectedRootIDs {
            var state = publishedSeededAuthorityStatesByRootID[rootID] ?? PublishedSeededAuthorityState(
                epoch: 0,
                pendingInvalidationGeneration: nil,
                pendingAcceptedMetadataWatermark: 0,
                activeMutationDepth: 0,
                isBlocked: false,
                isReconciling: false,
                reconciliationFailed: false,
                fullCrawlAttemptedGeneration: nil,
                fullCrawlCompletedGeneration: nil
            )
            let wasBlocked = state.isBlocked
            state.epoch &+= 1
            state.pendingInvalidationGeneration = max(
                state.pendingInvalidationGeneration ?? 0,
                event.invalidationGeneration
            )
            state.pendingAcceptedMetadataWatermark = max(
                state.pendingAcceptedMetadataWatermark,
                event.acceptedMetadataWatermark
            )
            state.isBlocked = true
            state.reconciliationFailed = false
            switch event.kind {
            case .mutationBegan:
                state.activeMutationDepth += 1
            case .mutationCompleted:
                state.activeMutationDepth = max(0, state.activeMutationDepth - 1)
            case .metadata:
                break
            }
            publishedSeededAuthorityStatesByRootID[rootID] = state
            if !wasBlocked, let root = rootStatesByID[rootID]?.root {
                invalidatePathMatchSnapshot(
                    affectedRootKinds: [root.kind],
                    reason: .catalogMutation,
                    affectedRootIDs: [rootID]
                )
            }
            seededAuthorityPendingGenerationByRootID[rootID] = max(
                seededAuthorityPendingGenerationByRootID[rootID] ?? 0,
                event.invalidationGeneration
            )
            schedulePublishedSeededAuthorityReconciliationIfPossible(rootID: rootID)
        }
    }
}
