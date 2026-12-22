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
    @discardableResult
    package func loadOrJoinPrimaryRoot(
        path: String,
        fileSystemSettings: FileSystemSettingsSnapshot,
        cancelUnderlyingLoadOnCallerCancellation: Bool = false
    ) async throws -> WorkspaceRootRecord {
        try await loadOrJoinPrimaryRoot(
            path: path,
            fileSystemSettings: fileSystemSettings,
            cancelUnderlyingLoadOnCallerCancellation: cancelUnderlyingLoadOnCallerCancellation,
            onLoaded: { $0 }
        )
    }

    /// A retained host acquires the exact root lifetime before leaving the store's delivery turn.
    /// It can then assemble a multi-root lease without another host pruning this root underneath it.
    package func loadOrJoinAndRetainPrimaryRoot(
        path: String,
        fileSystemSettings: FileSystemSettingsSnapshot,
        restorePresentation: Bool = false
    ) async throws -> (root: WorkspaceRootRecord, retention: RootRetention) {
        try await loadOrJoinPrimaryRoot(
            path: path,
            fileSystemSettings: fileSystemSettings,
            cancelUnderlyingLoadOnCallerCancellation: false
        ) { root in
            let retention = try retainRoots(ids: [root.id])
            if restorePresentation {
                // Runtime roots remain visible to headless readers after the last GUI presentation leaves.
                for lifetime in rootRetentions[retention.id] ?? [] {
                    rootPresentations[lifetime, default: .init()].runtimePresentationRetentions.insert(retention.id)
                }
                deliverRootPresentation(root)
            }
            return (root, retention)
        }
    }

    func loadOrJoinPrimaryRoot<Result: Sendable>(
        path: String,
        fileSystemSettings: FileSystemSettingsSnapshot,
        cancelUnderlyingLoadOnCallerCancellation: Bool,
        onLoaded: (WorkspaceRootRecord) throws -> Result
    ) async throws -> Result {
        guard let canonicalPath = StandardizedPath.canonicalWorkspaceRootPath(path) else {
            throw WorkspaceFileContextStoreError.catalogMaterializationFailed("Invalid configured workspace root path.")
        }
        let standardizedPath = (canonicalPath as NSString).standardizingPath
        try await waitForRootLoadAdmission(
            standardizedPath: standardizedPath,
            bypassToken: nil
        )
        try Task.checkCancellation()
        if let inFlight = rootLoadFlightsByPath[standardizedPath] {
            guard let inFlightConfiguration = rootLoadConfigurationsByPath[standardizedPath] else {
                throw WorkspaceFileContextStoreError.rootLoadInFlightWithDifferentConfiguration(standardizedPath)
            }
            guard inFlightConfiguration.kind == .primaryWorkspace else {
                throw WorkspaceFileContextStoreError.rootLoadInFlightWithDifferentKind(
                    path: standardizedPath,
                    existingKind: inFlightConfiguration.kind,
                    requestedKind: .primaryWorkspace
                )
            }
            return try await awaitRootLoadTask(
                inFlight,
                standardizedPath: standardizedPath,
                cancelUnderlyingLoadOnCallerCancellation: cancelUnderlyingLoadOnCallerCancellation,
                onLoaded: onLoaded
            )
        }
        if let existingID = rootIDsByStandardizedPath[standardizedPath],
           let existing = rootStatesByID[existingID]?.root
        {
            let existingKind = rootLoadConfigurationsByPath[standardizedPath]?.kind ?? existing.kind
            guard existingKind == .primaryWorkspace else {
                throw WorkspaceFileContextStoreError.rootAlreadyLoadedWithDifferentKind(
                    path: standardizedPath,
                    existingKind: existingKind,
                    requestedKind: .primaryWorkspace
                )
            }
            guard rootLoadConfigurationsByPath[standardizedPath] != nil else {
                throw WorkspaceFileContextStoreError.rootAlreadyLoadedWithDifferentConfiguration(standardizedPath)
            }
            return try onLoaded(existing)
        }
        return try await loadRoot(
            path: standardizedPath,
            isSystemRoot: false,
            kind: .primaryWorkspace,
            respectRepoIgnore: fileSystemSettings.respectRepoIgnore,
            respectCursorignore: fileSystemSettings.respectCursorignore,
            skipSymlinks: fileSystemSettings.skipSymlinks,
            enableHierarchicalIgnores: fileSystemSettings.enableHierarchicalIgnores,
            cancelUnderlyingLoadOnCallerCancellation: cancelUnderlyingLoadOnCallerCancellation,
            cancellationOwnerID: nil,
            sessionWorktreeReservationToken: nil,
            presentationDelivery: .none,
            onLoaded: onLoaded
        )
    }

    /// Git tools consume the catalog created by the first loader. Its settings govern that
    /// lifetime even when a window and the host observed different filesystem preferences.
    package func loadOrJoinGitDataRoot(
        path: String, fileSystemSettings: FileSystemSettingsSnapshot
    ) async throws -> (root: WorkspaceRootRef, retention: RootRetention) {
        try await loadRoot(
            path: path, isSystemRoot: false, kind: .workspaceGitData,
            respectRepoIgnore: fileSystemSettings.respectRepoIgnore,
            respectCursorignore: fileSystemSettings.respectCursorignore,
            skipSymlinks: fileSystemSettings.skipSymlinks,
            enableHierarchicalIgnores: fileSystemSettings.enableHierarchicalIgnores,
            cancelUnderlyingLoadOnCallerCancellation: true, cancellationOwnerID: nil,
            sessionWorktreeReservationToken: nil, presentationDelivery: .none,
            reuseExistingConfiguration: true
        ) { root in
            try Task.checkCancellation()
            guard let ref = exactRootRef(path: path, kind: .workspaceGitData), ref.id == root.id else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(root.id)
            }
            // Acquire the host's exact lifetime before this delivery stops blocking window detach.
            return try (ref, retainRoots(ids: [ref.id]))
        }
    }

    @discardableResult
    package func loadRoot(
        path: String,
        isSystemRoot: Bool = false,
        kind: WorkspaceRootKind? = nil,
        fileSystemSettings: FileSystemSettingsSnapshot,
        cancelUnderlyingLoadOnCallerCancellation: Bool = false,
        cancellationOwnerID: UUID? = nil,
        sessionWorktreeReservationToken: WorkspaceSessionWorktreeOwnershipToken? = nil
    ) async throws -> WorkspaceRootRecord {
        try await loadRoot(
            path: path,
            isSystemRoot: isSystemRoot,
            kind: kind,
            respectRepoIgnore: fileSystemSettings.respectRepoIgnore,
            respectCursorignore: fileSystemSettings.respectCursorignore,
            skipSymlinks: fileSystemSettings.skipSymlinks,
            enableHierarchicalIgnores: fileSystemSettings.enableHierarchicalIgnores,
            cancelUnderlyingLoadOnCallerCancellation: cancelUnderlyingLoadOnCallerCancellation,
            cancellationOwnerID: cancellationOwnerID,
            sessionWorktreeReservationToken: sessionWorktreeReservationToken
        )
    }

    /// An owning caller cancels and joins its underlying load. If publication already won,
    /// return the root even on cancellation so the caller can clean up that exact receipt.
    /// Shared callers retain prompt cancellation without cancelling the shared load.
    @discardableResult
    package func loadRoot(
        path: String,
        isSystemRoot: Bool = false,
        kind: WorkspaceRootKind? = nil,
        respectRepoIgnore: Bool = true,
        respectCursorignore: Bool = true,
        skipSymlinks: Bool = true,
        enableHierarchicalIgnores: Bool = true,
        cancelUnderlyingLoadOnCallerCancellation: Bool = false,
        cancellationOwnerID: UUID? = nil,
        sessionWorktreeReservationToken: WorkspaceSessionWorktreeOwnershipToken? = nil
    ) async throws -> WorkspaceRootRecord {
        try await loadRoot(
            path: path,
            isSystemRoot: isSystemRoot,
            kind: kind,
            respectRepoIgnore: respectRepoIgnore,
            respectCursorignore: respectCursorignore,
            skipSymlinks: skipSymlinks,
            enableHierarchicalIgnores: enableHierarchicalIgnores,
            cancelUnderlyingLoadOnCallerCancellation: cancelUnderlyingLoadOnCallerCancellation,
            cancellationOwnerID: cancellationOwnerID,
            sessionWorktreeReservationToken: sessionWorktreeReservationToken,
            presentationDelivery: cancelUnderlyingLoadOnCallerCancellation ? .onLoad : .ifAlreadyPublished,
            onLoaded: { $0 }
        )
    }

    /// Claims the exact lifetime until the caller attaches its shell or abandons the receipt.
    package func loadRootForPresentation(
        path: String,
        isSystemRoot: Bool = false,
        kind: WorkspaceRootKind? = nil,
        respectRepoIgnore: Bool,
        respectCursorignore: Bool,
        skipSymlinks: Bool,
        enableHierarchicalIgnores: Bool,
        cancellationOwnerID: UUID? = nil
    ) async throws -> RootPresentationHandoff {
        try await loadRoot(
            path: path,
            isSystemRoot: isSystemRoot,
            kind: kind,
            respectRepoIgnore: respectRepoIgnore,
            respectCursorignore: respectCursorignore,
            skipSymlinks: skipSymlinks,
            enableHierarchicalIgnores: enableHierarchicalIgnores,
            cancelUnderlyingLoadOnCallerCancellation: true,
            cancellationOwnerID: cancellationOwnerID,
            sessionWorktreeReservationToken: nil,
            presentationDelivery: .onLoad
        ) { root in
            guard !unfinalizedLoadedRootIDs.contains(root.id),
                  let state = rootStatesByID[root.id]
            else { throw WorkspaceFileContextStoreError.rootNotLoaded(root.id) }
            let lifetime = RetainedRootLifetime(rootID: root.id, lifetimeID: state.lifetimeID)
            let id = UUID()
            let generation = rootPresentations[lifetime, default: .init()].attachmentGeneration
            rootPresentations[lifetime, default: .init()].pendingHandoffs.insert(id)
            return RootPresentationHandoff(store: self, root: root, id: id, lifetimeID: state.lifetimeID, attachmentGeneration: generation)
        }
    }

    enum RootPresentationDelivery {
        case none
        case ifAlreadyPublished
        case onLoad
    }

    func loadRoot<Result: Sendable>(
        path: String,
        isSystemRoot: Bool,
        kind: WorkspaceRootKind?,
        respectRepoIgnore: Bool,
        respectCursorignore: Bool,
        skipSymlinks: Bool,
        enableHierarchicalIgnores: Bool,
        cancelUnderlyingLoadOnCallerCancellation: Bool,
        cancellationOwnerID: UUID?,
        sessionWorktreeReservationToken: WorkspaceSessionWorktreeOwnershipToken?,
        presentationDelivery: RootPresentationDelivery,
        reuseExistingConfiguration: Bool = false,
        onLoaded: (WorkspaceRootRecord) throws -> Result
    ) async throws -> Result {
        let standardizedPath = (path as NSString).standardizingPath
        #if DEBUG
            let rootLoadRouteStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let rootLoadName = URL(fileURLWithPath: standardizedPath).lastPathComponent
        #endif
        try await waitForRootLoadAdmission(
            standardizedPath: standardizedPath,
            bypassToken: sessionWorktreeReservationToken
        )
        try Task.checkCancellation()
        if let sessionWorktreeReservationToken {
            guard sessionWorktreeReservedPathsByToken[
                sessionWorktreeReservationToken
            ]?.contains(standardizedPath) == true else {
                throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
            }
        }
        let loadConfiguration = RootLoadConfiguration(
            kind: kind ?? (isSystemRoot ? .supplementalSystem : .primaryWorkspace),
            gitignorePolicyIdentity: .current,
            respectRepoIgnore: respectRepoIgnore,
            respectCursorignore: respectCursorignore,
            skipSymlinks: skipSymlinks,
            enableHierarchicalIgnores: enableHierarchicalIgnores
        )
        if let inFlight = rootLoadFlightsByPath[standardizedPath] {
            guard let inFlightConfiguration = rootLoadConfigurationsByPath[standardizedPath] else {
                throw WorkspaceFileContextStoreError.rootLoadInFlightWithDifferentConfiguration(standardizedPath)
            }
            guard inFlightConfiguration.kind == loadConfiguration.kind else {
                throw WorkspaceFileContextStoreError.rootLoadInFlightWithDifferentKind(
                    path: standardizedPath,
                    existingKind: inFlightConfiguration.kind,
                    requestedKind: loadConfiguration.kind
                )
            }
            guard reuseExistingConfiguration || inFlightConfiguration == loadConfiguration else {
                throw WorkspaceFileContextStoreError.rootLoadInFlightWithDifferentConfiguration(standardizedPath)
            }
            if let sessionWorktreeReservationToken {
                registerSessionWorktreeReservationLoadFlight(
                    inFlight,
                    standardizedPath: standardizedPath,
                    token: sessionWorktreeReservationToken
                )
            }
            #if DEBUG
                restorePerfRecorder.event(
                    "store.rootLoad.joinInFlight",
                    fields: [
                        "rootName": rootLoadName,
                        "kind": "\(loadConfiguration.kind)"
                    ]
                )
                if let rootLoadDidJoinInFlightHandler {
                    await rootLoadDidJoinInFlightHandler(standardizedPath)
                }
            #endif
            let deliversPresentation = presentationDelivery == .onLoad
                || (presentationDelivery == .ifAlreadyPublished && finalizedRootLoad(inFlight.completion) != nil)
            return try await awaitRootLoadTask(
                inFlight,
                standardizedPath: standardizedPath,
                cancelUnderlyingLoadOnCallerCancellation: cancelUnderlyingLoadOnCallerCancellation,
                cancellationOwnerID: cancellationOwnerID
            ) { root in
                let result = try onLoaded(root)
                if deliversPresentation {
                    deliverRootPresentation(root)
                }
                return result
            }
        }
        if let existingID = rootIDsByStandardizedPath[standardizedPath],
           let existing = rootStatesByID[existingID]?.root
        {
            let existingKind = rootLoadConfigurationsByPath[standardizedPath]?.kind ?? existing.kind
            guard existingKind == loadConfiguration.kind else {
                throw WorkspaceFileContextStoreError.rootAlreadyLoadedWithDifferentKind(
                    path: standardizedPath,
                    existingKind: existingKind,
                    requestedKind: loadConfiguration.kind
                )
            }
            guard let existingConfiguration = rootLoadConfigurationsByPath[standardizedPath],
                  reuseExistingConfiguration || existingConfiguration == loadConfiguration
            else {
                throw WorkspaceFileContextStoreError.rootAlreadyLoadedWithDifferentConfiguration(standardizedPath)
            }
            let result = try onLoaded(existing)
            if presentationDelivery != .none {
                deliverRootPresentation(existing)
            }
            #if DEBUG
                restorePerfRecorder.event(
                    "store.rootLoad.existing",
                    fields: [
                        "rootName": rootLoadName,
                        "rootID": restorePerfRecorder.shortID(existing.id),
                        "kind": "\(loadConfiguration.kind)",
                        "duration": rootLoadRouteStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return result
        }

        #if DEBUG
            restorePerfRecorder.event(
                "store.rootLoad.scheduled",
                fields: [
                    "rootName": rootLoadName,
                    "kind": "\(loadConfiguration.kind)"
                ]
            )
        #endif
        let completion = RootLoadFlightCompletion()
        let waiterTracker = RootLoadFlightWaiterTracker()
        let task = Task { [weak self] in
            guard let self else { throw WorkspaceFileContextStoreError.storeDeallocated }
            return try await FileSystemService.withContentReadForegroundActivity(kind: .rootLoad) {
                try await self.performLoadRoot(
                    standardizedPath: standardizedPath,
                    isSystemRoot: isSystemRoot,
                    kind: kind,
                    respectRepoIgnore: respectRepoIgnore,
                    respectCursorignore: respectCursorignore,
                    skipSymlinks: skipSymlinks,
                    enableHierarchicalIgnores: enableHierarchicalIgnores,
                    completion: completion,
                    waiterTracker: waiterTracker
                )
            }
        }
        let flightID = UUID()
        let flight = RootLoadFlight(
            id: flightID,
            task: task,
            completion: completion,
            waiterTracker: waiterTracker
        )
        rootLoadFlightsByPath[standardizedPath] = flight
        rootLoadConfigurationsByPath[standardizedPath] = loadConfiguration
        if let sessionWorktreeReservationToken {
            registerSessionWorktreeReservationLoadFlight(
                flight,
                standardizedPath: standardizedPath,
                token: sessionWorktreeReservationToken
            )
        }
        let cleanupTask = Task<Void, Never> { [weak self] in
            _ = await task.result
            await self?.clearCompletedRootLoadTask(
                standardizedPath: standardizedPath,
                flight: flight
            )
        }
        #if DEBUG
            rootLoadCleanupTaskDidLaunchHandlerForTesting?(cleanupTask)
        #endif
        _ = cleanupTask
        return try await awaitRootLoadTask(
            flight,
            standardizedPath: standardizedPath,
            cancelUnderlyingLoadOnCallerCancellation: cancelUnderlyingLoadOnCallerCancellation,
            cancellationOwnerID: cancellationOwnerID
        ) { root in
            let result = try onLoaded(root)
            if presentationDelivery == .onLoad {
                deliverRootPresentation(root)
            }
            return result
        }
    }

    func deliverRootPresentation(_ root: WorkspaceRootRecord) {
        guard !Task.isCancelled, let state = rootStatesByID[root.id] else { return }
        let lifetime = RetainedRootLifetime(rootID: root.id, lifetimeID: state.lifetimeID)
        rootPresentations[lifetime, default: .init()].deliveryGeneration &+= 1
        deferredRootUnloads.remove(lifetime)
    }

    package func settleRootPresentation(
        _ handoff: RootPresentationHandoff,
        attached: Bool,
        detachIfUnowned: Bool,
        viewportID: DomainWorkspaceViewportID? = nil
    ) async {
        let lifetime = RetainedRootLifetime(rootID: handoff.root.id, lifetimeID: handoff.lifetimeID)
        guard rootStatesByID[lifetime.rootID]?.lifetimeID == lifetime.lifetimeID,
              var presentation = rootPresentations[lifetime],
              presentation.pendingHandoffs.remove(handoff.id) != nil
        else { return }
        if attached {
            if let viewportID { presentation.attachedViewports.insert(viewportID) }
            presentation.attachmentGeneration &+= 1
            deferredRootUnloads.remove(lifetime)
        }
        rootPresentations[lifetime] = presentation
        guard !attached, detachIfUnowned, presentation.pendingHandoffs.isEmpty else { return }
        if presentation.attachmentGeneration == handoff.attachmentGeneration {
            await detachRootPresentations(ids: [lifetime.rootID])
        } else {
            // A successor may have attached and later detached while this older receipt was pending.
            // Consume that real detach without giving the stale receipt a new detach of its own.
            await pruneUnretainedDeferredRoots(ids: [lifetime.rootID])
        }
    }

    func awaitRootLoadTask<Result: Sendable>(
        _ flight: RootLoadFlight,
        standardizedPath: String,
        cancelUnderlyingLoadOnCallerCancellation: Bool,
        cancellationOwnerID: UUID? = nil,
        onLoaded: (WorkspaceRootRecord) throws -> Result
    ) async throws -> Result {
        let waiterKind: RootLoadFlightWaiterTracker.WaiterKind = cancelUnderlyingLoadOnCallerCancellation
            ? .owning
            : .shared
        let waiterID = flight.waiterTracker.enter(
            kind: waiterKind,
            cancellationOwnerID: cancellationOwnerID
        )
        #if DEBUG
            rootLoadWaiterDidEnterHandlerForTesting?(standardizedPath, cancelUnderlyingLoadOnCallerCancellation)
        #endif
        defer {
            if flight.waiterTracker.exit(waiterID, kind: waiterKind) {
                flight.task.cancel()
            }
        }

        let race = RootLoadTaskWaitRace()
        #if DEBUG
            let settlementHook = rootLoadSettlementHandlerForTesting
        #endif
        let bridgeTask = Task {
            let result = await flight.task.result
            #if DEBUG
                if !cancelUnderlyingLoadOnCallerCancellation, case .success = result, let settlementHook {
                    await settlementHook(standardizedPath, .sharedDelivery)
                }
            #endif
            race.resolve(result)
        }
        defer { bridgeTask.cancel() }

        do {
            let root = try await withTaskCancellationHandler {
                try await race.value()
            } onCancel: {
                switch flight.waiterTracker.cancelWaiter(waiterID, kind: waiterKind) {
                case .cancelUnderlyingTask:
                    flight.task.cancel()
                    if !cancelUnderlyingLoadOnCallerCancellation {
                        race.cancel()
                    }
                case .cancelWaiterOnly:
                    race.cancel()
                }
            }
            if cancelUnderlyingLoadOnCallerCancellation {
                #if DEBUG
                    if let rootLoadWillReturnHandlerForTesting {
                        await rootLoadWillReturnHandlerForTesting(standardizedPath, root.id)
                    }
                #endif
                // Even after cancellation an owning caller must receive a committed root so it
                // can clean up its exact receipt. The presentation is attached only for live callers.
            } else {
                try Task.checkCancellation()
            }
            // Cleanup can remove a completed flight before its callers resume. The
            // committed lifetime must still be live even when the flight is gone.
            guard finalizedRootLoad(flight.completion)?.rootID == root.id else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(root.id)
            }
            let result = try onLoaded(root)
            if !cancelUnderlyingLoadOnCallerCancellation {
                flight.waiterTracker.markSharedDelivery()
            }
            return result
        } catch {
            if flight.waiterTracker.exit(waiterID, kind: waiterKind) {
                flight.task.cancel()
            }
            await settleRootLoadPresentation(completion: flight.completion, waiterTracker: flight.waiterTracker)
            throw error
        }
    }

    func resolveRootLoadFlightPath(for path: String) -> String? {
        let rawStandardized = StandardizedPath.absolute(path)
        if rootLoadFlightsByPath[rawStandardized] != nil {
            return rawStandardized
        }
        guard let canonical = StandardizedPath.canonicalWorkspaceRootPath(path) else {
            return nil
        }
        let canonicalStandardized = StandardizedPath.absolute(canonical)
        if rootLoadFlightsByPath[canonicalStandardized] != nil {
            return canonicalStandardized
        }
        return rootLoadFlightsByPath.keys.first { key in
            StandardizedPath.canonicalWorkspaceRootPath(key).map(StandardizedPath.absolute) == canonicalStandardized
        }
    }

    package func cancelRootLoad(path: String, ownerID: UUID? = nil) {
        guard let standardizedPath = resolveRootLoadFlightPath(for: path),
              let flight = rootLoadFlightsByPath[standardizedPath]
        else { return }
        guard flight.waiterTracker.requestPathCancellation(ownerID: ownerID) else {
            return
        }
        flight.task.cancel()
        // Keep the flight discoverable until a provisional root finishes observation or rolls back.
        if let identity = flight.completion.identity(), unfinalizedLoadedRootIDs.contains(identity.rootID) { return }
        removeRootLoadFlight(standardizedPath: standardizedPath, expectedFlightID: flight.id)
    }

    func clearCompletedRootLoadTask(
        standardizedPath: String,
        flight: RootLoadFlight
    ) async {
        #if DEBUG
            if let rootLoadSettlementHandlerForTesting {
                await rootLoadSettlementHandlerForTesting(standardizedPath, .flightCleanup)
            }
        #endif
        removeRootLoadFlight(standardizedPath: standardizedPath, expectedFlightID: flight.id)
        await settleRootLoadPresentation(completion: flight.completion, waiterTracker: flight.waiterTracker)
    }

    func finalizedRootLoad(_ completion: RootLoadFlightCompletion) -> RootLoadCompletionIdentity? {
        guard let identity = completion.identity(),
              rootStatesByID[identity.rootID]?.lifetimeID == identity.lifetimeID,
              !unfinalizedLoadedRootIDs.contains(identity.rootID)
        else { return nil }
        return identity
    }

    func settleRootLoadPresentation(
        completion: RootLoadFlightCompletion,
        waiterTracker: RootLoadFlightWaiterTracker
    ) async {
        guard let identity = finalizedRootLoad(completion) else { return }
        let lifetime = RetainedRootLifetime(rootID: identity.rootID, lifetimeID: identity.lifetimeID)
        // Even after the flight was unregistered, a direct load may have claimed this root.
        if rootPresentations[lifetime, default: .init()].deliveryGeneration == identity.presentationDelivery,
           waiterTracker.hasDepartedOwningPresentation()
        {
            deferredRootUnloads.insert(lifetime)
        }
        // An existing deferred intent can also come from a presentation that explicitly left
        // while a shared bridge was still delivering. The final cancelled waiter settles it.
        if !waiterTracker.hasActiveWaiters(), !waiterTracker.hasDeliveredSharedRoot() {
            await pruneUnretainedDeferredRoots(ids: [identity.rootID])
        }
    }

    func removeRootLoadFlight(
        standardizedPath: String,
        expectedFlightID: UUID
    ) {
        guard rootLoadFlightsByPath[standardizedPath]?.id == expectedFlightID else { return }
        rootLoadFlightsByPath.removeValue(forKey: standardizedPath)
        if rootIDsByStandardizedPath[standardizedPath] == nil {
            rootLoadConfigurationsByPath.removeValue(forKey: standardizedPath)
        }
    }

    func performLoadRoot(
        standardizedPath: String,
        isSystemRoot: Bool,
        kind: WorkspaceRootKind?,
        respectRepoIgnore: Bool,
        respectCursorignore: Bool,
        skipSymlinks: Bool,
        enableHierarchicalIgnores: Bool,
        completion: RootLoadFlightCompletion,
        waiterTracker: RootLoadFlightWaiterTracker
    ) async throws -> WorkspaceRootRecord {
        #if DEBUG
            let benchmarkMetricTag = WorkspaceContextStartupInstrumentation.currentBenchmarkMetricTag
            let benchmarkFilesystemStarted = DispatchTime.now().uptimeNanoseconds
            defer {
                let finished = DispatchTime.now().uptimeNanoseconds
                WorkspaceContextStartupInstrumentation.recordBenchmarkFilesystemWork(
                    tag: benchmarkMetricTag,
                    durationMicroseconds: finished >= benchmarkFilesystemStarted
                        ? (finished - benchmarkFilesystemStarted) / 1000
                        : 0,
                    itemCount: 1
                )
            }
        #endif
        if let existingID = rootIDsByStandardizedPath[standardizedPath],
           let existingState = rootStatesByID[existingID]
        {
            let lifetime = RetainedRootLifetime(rootID: existingID, lifetimeID: existingState.lifetimeID)
            rootPresentations[lifetime, default: .init()].deliveryWaiters = waiterTracker
            completion.record(
                rootID: existingID,
                lifetimeID: existingState.lifetimeID,
                presentationDelivery: rootPresentations[lifetime, default: .init()].deliveryGeneration
            )
            return existingState.root
        }

        #if DEBUG
            if let rootLoadWillStartHandler {
                await rootLoadWillStartHandler(standardizedPath)
            }
        #endif

        let rootURL = URL(fileURLWithPath: standardizedPath).standardizedFileURL
        #if DEBUG
            let performLoadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            restorePerfRecorder.event(
                "store.rootLoad.begin",
                fields: [
                    "rootName": rootURL.lastPathComponent,
                    "kind": "\(kind ?? (isSystemRoot ? .supplementalSystem : .primaryWorkspace))",
                    "isSystemRoot": "\(isSystemRoot)"
                ]
            )
        #endif
        let root = if let kind {
            WorkspaceRootRecord(name: rootURL.lastPathComponent, fullPath: rootURL.path, kind: kind)
        } else {
            WorkspaceRootRecord(name: rootURL.lastPathComponent, fullPath: rootURL.path, isSystemRoot: isSystemRoot)
        }
        let service = try await fileSystemFactory(
            path: root.fullPath,
            respectRepoIgnore: respectRepoIgnore,
            respectCursorignore: respectCursorignore,
            skipSymlinks: skipSymlinks,
            enableHierarchicalIgnores: enableHierarchicalIgnores
        )
        #if DEBUG
            if let watcherActivationFailurePointForNewServicesForTesting {
                await service.setWatcherActivationFailureForTesting(
                    watcherActivationFailurePointForNewServicesForTesting
                )
            }
        #endif

        #if DEBUG
            var rootRecordCreatedFields: [String: String] = [
                "rootName": root.name,
                "rootID": restorePerfRecorder.shortID(root.id),
                "kind": "\(root.kind)",
                "durationSinceStoreRootLoadBegin": performLoadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
            ]
            rootRecordCreatedFields.merge(
                WorkspaceRootLoadFieldHooks.rootRecordCreatedFields(forPath: standardizedPath),
                uniquingKeysWith: { _, diagnostic in diagnostic }
            )
            restorePerfRecorder.event("store.rootLoad.rootRecordCreated", fields: rootRecordCreatedFields)
        #endif

        var state = RootState(
            lifetimeID: UUID(),
            root: root,
            service: service,
            folderIDsByRelativePath: [:],
            fileIDsByRelativePath: [:],
            childFolderIDsByFolderID: [:],
            childFileIDsByFolderID: [:]
        )

        var stagedIndexes = RootIndexBuffers()
        let rootFolder = WorkspaceFolderRecord(
            id: root.id,
            rootID: root.id,
            name: root.name,
            relativePath: "",
            fullPath: root.fullPath,
            parentFolderID: nil
        )
        stagedIndexes.foldersByID[rootFolder.id] = rootFolder
        stagedIndexes.folderIDsByStandardizedFullPath[rootFolder.standardizedFullPath] = rootFolder.id
        state.folderIDsByRelativePath[""] = rootFolder.id

        #if DEBUG
            let coldStartWalkStart = WorkspaceFileSearchDebugTiming.now()
            let walkStartMS = restorePerfRecorder.timestampMSIfEnabled()
            var chunkCount = 0
        #endif
        for try await event in await service.loadContentsInChunks(of: rootURL) {
            try Task.checkCancellation()
            guard case let .preparedItems(chunk) = event else { continue }
            #if DEBUG
                chunkCount += 1
                if chunkCount == 1 {
                    var firstChunkFields: [String: String] = [
                        "rootName": root.name,
                        "rootID": restorePerfRecorder.shortID(root.id),
                        "chunkFolders": "\(chunk.folders.count)",
                        "chunkFiles": "\(chunk.files.count)",
                        "durationSinceStoreRootLoadBegin": performLoadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                    firstChunkFields.merge(
                        WorkspaceRootLoadFieldHooks.firstPreparedChunkFields(forPath: standardizedPath),
                        uniquingKeysWith: { _, diagnostic in diagnostic }
                    )
                    restorePerfRecorder.event("store.rootLoad.firstPreparedChunk", fields: firstChunkFields)
                }
            #endif
            indexFolders(chunk.folders, root: root, state: &state, indexes: &stagedIndexes)
            indexFiles(chunk.files, root: root, state: &state, indexes: &stagedIndexes)
        }
        try Task.checkCancellation()
        #if DEBUG
            WorkspaceFileSearchDebugContext.coldStartCollector?.recordRootCrawl(
                nanoseconds: WorkspaceFileSearchDebugTiming.elapsed(
                    since: coldStartWalkStart,
                    through: WorkspaceFileSearchDebugTiming.now()
                ),
                files: stagedIndexes.filesByID.count,
                folders: stagedIndexes.foldersByID.count
            )
            restorePerfRecorder.event(
                "store.rootLoad.walk",
                fields: [
                    "rootName": root.name,
                    "chunkCount": "\(chunkCount)",
                    "folders": "\(stagedIndexes.foldersByID.count)",
                    "files": "\(stagedIndexes.filesByID.count)",
                    "duration": walkStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            let commitStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif

        commit(stagedIndexes)
        #if DEBUG
            restorePerfRecorder.event(
                "store.rootLoad.commit",
                fields: [
                    "rootName": root.name,
                    "folders": "\(stagedIndexes.foldersByID.count)",
                    "files": "\(stagedIndexes.filesByID.count)",
                    "duration": commitStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        if root.kind == .sessionWorktree {
            sessionRootLifetimeClock.advance()
        }
        rootIDsByStandardizedPath[root.standardizedFullPath] = root.id
        rootStatesByID[root.id] = state
        unfinalizedLoadedRootIDs.insert(root.id)
        let lifetime = RetainedRootLifetime(rootID: root.id, lifetimeID: state.lifetimeID)
        rootPresentations[lifetime, default: .init()].deliveryWaiters = waiterTracker
        rootLifetimeTokensByID.updateValue(WorkspaceContextRootLifetimeToken(), forKey: root.id)?.revoke()
        completion.record(rootID: root.id, lifetimeID: state.lifetimeID, presentationDelivery: 0)
        rootLoadOrder.append(root.id)
        appliedIndexGenerationsByRootID[root.id] = 0
        catalogGenerationsByRootID[root.id] = 0
        #if DEBUG
            rootCrawlCountsByRootID[root.id, default: 0] += 1
        #endif
        invalidatePathMatchSnapshot(
            affectedRootKinds: [root.kind],
            reason: .rootLoad,
            affectedRootIDs: [root.id]
        )
        publishSearchCatalogChangeEvent(WorkspaceSearchCatalogChangeEvent(
            rootID: root.id,
            rootPath: root.standardizedFullPath,
            rootLifetimeID: state.lifetimeID,
            rootAppliedIndexGeneration: appliedIndexGenerationsByRootID[root.id],
            kind: .rootLoaded
        ))
        do {
            #if DEBUG
                if let observeRepositoryExcludesWillBeginHandlerForTesting {
                    await observeRepositoryExcludesWillBeginHandlerForTesting(root.id, root.standardizedFullPath)
                }
            #endif
            try await observeRepositoryExcludes(rootID: root.id)
        } catch {
            await unloadRoot(id: root.id)
            throw error
        }
        unfinalizedLoadedRootIDs.remove(root.id)
        await settleRootLoadPresentation(completion: completion, waiterTracker: waiterTracker)
        if root.kind == .sessionWorktree,
           startupFeatureFlags.observeDiffSeededWorktreeStartup,
           rootStatesByID[root.id]?.lifetimeID == state.lifetimeID
        {
            let observation = try? await admitReusableSnapshotForLoadedRoot(
                rootID: root.id,
                expectedStandardizedPath: root.standardizedFullPath
            )
            #if DEBUG
                automaticReusableSnapshotAdmissionResultsByRootIDForTesting[root.id] = observation
            #endif
        }
        if rootStatesByID[root.id]?.lifetimeID == state.lifetimeID {
            let rootEpoch = WorkspaceCodemapRootEpoch(
                rootID: root.id,
                rootLifetimeID: state.lifetimeID
            )
            recordCodemapRootReadyForGraphIndexBuild(rootEpoch: rootEpoch)
            publishCodemapRootStatusesIfChanged()
            scheduleCodemapGraphIndexBuildAfterRootReady(rootEpoch: rootEpoch)
        }
        #if DEBUG
            restorePerfRecorder.event(
                "store.rootLoad.end",
                fields: [
                    "rootName": root.name,
                    "rootID": restorePerfRecorder.shortID(root.id),
                    "folders": "\(stagedIndexes.foldersByID.count)",
                    "files": "\(stagedIndexes.filesByID.count)",
                    "duration": performLoadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        return root
    }

    #if DEBUG
        func automaticReusableSnapshotAdmissionResultForTesting(
            rootID: UUID
        ) -> WorkspaceRootReusableSnapshotCoordinator.ObservationResult? {
            automaticReusableSnapshotAdmissionResultsByRootIDForTesting[rootID]
        }
    #endif

    /// Constructs fresh target-local IDs and records for a pending seeded root.
    /// No source-worktree record, metadata, descriptor, or cache is reused.
    func makePendingSeededRootTopology(
        standardizedPath: String,
        service: FileSystemService,
        inventorySnapshot: FileSystemSeededInventorySnapshot? = nil,
        root existingRoot: WorkspaceRootRecord? = nil,
        lifetimeID existingLifetimeID: UUID? = nil
    ) throws -> (state: RootState, indexes: RootIndexBuffers) {
        let rootURL = URL(fileURLWithPath: standardizedPath).standardizedFileURL
        let root = existingRoot ?? WorkspaceRootRecord(
            name: rootURL.lastPathComponent,
            fullPath: rootURL.path,
            kind: .sessionWorktree
        )
        var state = RootState(
            lifetimeID: existingLifetimeID ?? UUID(),
            root: root,
            service: service,
            folderIDsByRelativePath: [:],
            fileIDsByRelativePath: [:],
            childFolderIDsByFolderID: [:],
            childFileIDsByFolderID: [:]
        )
        var indexes = RootIndexBuffers()
        let rootFolder = WorkspaceFolderRecord(
            id: root.id,
            rootID: root.id,
            name: root.name,
            relativePath: "",
            fullPath: root.fullPath,
            parentFolderID: nil
        )
        indexes.foldersByID[rootFolder.id] = rootFolder
        indexes.folderIDsByStandardizedFullPath[rootFolder.standardizedFullPath] = rootFolder.id
        state.folderIDsByRelativePath[""] = rootFolder.id

        if let inventorySnapshot {
            let reader = try inventorySnapshot.makeReader()
            while let item = try reader.next() {
                let dto = FSItemDTO(
                    relativePath: item.relativePath,
                    isDirectory: item.isDirectory,
                    hierarchy: item.relativePath.split(separator: "/").count
                )
                if item.isDirectory {
                    indexFolders([dto], root: root, state: &state, indexes: &indexes)
                } else {
                    indexFiles([dto], root: root, state: &state, indexes: &indexes)
                }
            }
        }
        return (state, indexes)
    }

    func waitForRootUnloadIfNeeded(standardizedPath: String) async throws {
        try Task.checkCancellation()
        while unloadingRootPaths.contains(standardizedPath) {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    unloadWaitersByRootPath[standardizedPath, default: [:]][waiterID] = continuation
                }
            } onCancel: {
                Task { await self.cancelRootUnloadWaiter(standardizedPath: standardizedPath, waiterID: waiterID) }
            }
            try Task.checkCancellation()
        }
    }

    func waitForRootLoadAdmission(
        standardizedPath: String,
        bypassToken: WorkspaceSessionWorktreeOwnershipToken?
    ) async throws {
        while true {
            // Either wait can resume after another unload has started.
            try await waitForRootUnloadIfNeeded(standardizedPath: standardizedPath)
            guard let pendingID = pendingSeededRootIDsByStandardizedPath[standardizedPath],
                  let pending = pendingSeededRootsByID[pendingID] else { return }
            if pending.token == bypassToken {
                throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
            }
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    pendingSeededRootVisibilityWaitersByPath[standardizedPath, default: [:]][waiterID] = continuation
                }
            } onCancel: {
                Task {
                    await self.cancelPendingSeededRootVisibilityWaiter(
                        standardizedPath: standardizedPath,
                        waiterID: waiterID
                    )
                }
            }
            try Task.checkCancellation()
        }
    }

    func cancelPendingSeededRootVisibilityWaiter(
        standardizedPath: String,
        waiterID: UUID
    ) {
        guard let continuation = pendingSeededRootVisibilityWaitersByPath[standardizedPath]?
            .removeValue(forKey: waiterID)
        else { return }
        if pendingSeededRootVisibilityWaitersByPath[standardizedPath]?.isEmpty == true {
            pendingSeededRootVisibilityWaitersByPath.removeValue(forKey: standardizedPath)
        }
        continuation.resume(throwing: CancellationError())
    }

    func finishPendingSeededRootVisibility(path: String) {
        let waiters = pendingSeededRootVisibilityWaitersByPath.removeValue(forKey: path) ?? [:]
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    func cancelRootUnloadWaiter(standardizedPath: String, waiterID: UUID) {
        guard let waiter = unloadWaitersByRootPath[standardizedPath]?.removeValue(forKey: waiterID) else { return }
        if unloadWaitersByRootPath[standardizedPath]?.isEmpty == true {
            unloadWaitersByRootPath.removeValue(forKey: standardizedPath)
        }
        waiter.resume(throwing: CancellationError())
    }

    func finishRootUnload(for standardizedPaths: [String]) {
        for path in standardizedPaths {
            unloadingRootPaths.remove(path)
            let waiters = unloadWaitersByRootPath.removeValue(forKey: path) ?? [:]
            for waiter in waiters.values {
                waiter.resume()
            }
        }
    }

    /// Retain exact already-loaded root lifetimes without changing catalog or workspace authority.
    /// An unloading root has already been removed from rootStatesByID before the first teardown await.
    package func retainRoots(ids: [UUID]) throws -> RootRetention {
        var lifetimes: Set<RetainedRootLifetime> = []
        var lifetimeTokens: [WorkspaceContextRootLifetimeToken] = []
        for id in Set(ids) {
            guard !unfinalizedLoadedRootIDs.contains(id),
                  let state = rootStatesByID[id],
                  let lifetimeToken = rootLifetimeTokensByID[id]
            else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(id)
            }
            lifetimes.insert(.init(rootID: id, lifetimeID: state.lifetimeID))
            lifetimeTokens.append(lifetimeToken)
        }
        let token = RootRetention(id: UUID(), lifetimeTokens: lifetimeTokens)
        rootRetentions[token.id] = lifetimes
        for lifetime in lifetimes {
            rootRetentionCounts[lifetime, default: 0] += 1
        }
        return token
    }

    package func isRootRetentionCurrent(_ token: RootRetention) -> Bool {
        guard let lifetimes = rootRetentions[token.id] else { return false }
        return lifetimes.allSatisfy { rootStatesByID[$0.rootID]?.lifetimeID == $0.lifetimeID }
    }

    /// Explicit and idempotent. Deferred unload is joined only after the last exact lease ends;
    /// a later load request cancels the old deferred intent and a stale lease cannot unload a successor.
    package func releaseRootRetention(_ token: RootRetention) async {
        guard let lifetimes = rootRetentions.removeValue(forKey: token.id) else { return }
        var ready: [UUID] = []
        for lifetime in lifetimes {
            rootPresentations[lifetime]?.runtimePresentationRetentions.remove(token.id)
            let remaining = (rootRetentionCounts[lifetime] ?? 1) - 1
            if remaining > 0 {
                rootRetentionCounts[lifetime] = remaining
            } else {
                rootRetentionCounts.removeValue(forKey: lifetime)
                if rootPresentations[lifetime]?.blocksRemoval != true,
                   deferredRootUnloads.remove(lifetime) != nil,
                   rootStatesByID[lifetime.rootID]?.lifetimeID == lifetime.lifetimeID
                {
                    ready.append(lifetime.rootID)
                }
            }
        }
        await unloadRoots(ids: ready)
    }

    /// An unloaded presentation no longer projects this root, even though an admitted
    /// consumer can still query its exact retained lifetime. A new load can reattach it.
    func isDetachedRetainedRoot(_ rootID: UUID) -> Bool {
        guard let state = rootStatesByID[rootID] else { return false }
        return deferredRootUnloads.contains(.init(rootID: rootID, lifetimeID: state.lifetimeID))
    }

    package func unloadRoot(id rootID: UUID) async {
        await unloadRoots(ids: [rootID])
    }

    /// Authoritative removal invalidates the lifetime even if an execution still holds a receipt.
    package func unloadRoots(ids rootIDs: [UUID]) async {
        await unloadRoots(ids: rootIDs, preservingRetainedLifetimes: false)
    }

    /// Ordinary presentation loss leaves only exact retained lifetimes loaded.
    package func detachRootPresentations(
        ids rootIDs: [UUID],
        viewportID: DomainWorkspaceViewportID? = nil,
        clearAllViewports: Bool = false
    ) async {
        if clearAllViewports {
            for rootID in rootIDs {
                guard let state = rootStatesByID[rootID] else { continue }
                let lifetime = RetainedRootLifetime(rootID: rootID, lifetimeID: state.lifetimeID)
                rootPresentations[lifetime]?.attachedViewports.removeAll()
            }
        } else if let viewportID {
            for rootID in rootIDs {
                guard let state = rootStatesByID[rootID] else { continue }
                let lifetime = RetainedRootLifetime(rootID: rootID, lifetimeID: state.lifetimeID)
                rootPresentations[lifetime]?.attachedViewports.remove(viewportID)
            }
        }
        await unloadRoots(ids: rootIDs, preservingRetainedLifetimes: true)
    }

    package func detachAllRootPresentations(viewportID: DomainWorkspaceViewportID) async {
        let ids = rootPresentations.compactMap { lifetime, presentation in
            presentation.attachedViewports.contains(viewportID) ? lifetime.rootID : nil
        }
        await detachRootPresentations(ids: ids, viewportID: viewportID)
    }

    /// Prune only deferred-unload roots that currently have zero active retentions.
    package func pruneUnretainedDeferredRoots(ids rootIDs: [UUID]) async {
        var seen = Set<UUID>()
        var pruneIDs: [UUID] = []
        for rootID in rootIDs where seen.insert(rootID).inserted {
            guard let state = rootStatesByID[rootID] else { continue }
            let lifetime = RetainedRootLifetime(rootID: rootID, lifetimeID: state.lifetimeID)
            guard deferredRootUnloads.contains(lifetime),
                  rootPresentations[lifetime]?.blocksRemoval != true,
                  rootRetentionCounts[lifetime, default: 0] == 0
            else { continue }
            pruneIDs.append(rootID)
        }
        guard !pruneIDs.isEmpty else { return }
        await unloadRoots(ids: pruneIDs)
    }

    func unloadRoots(ids rootIDs: [UUID], preservingRetainedLifetimes: Bool) async {
        var seenRootIDs = Set<UUID>()
        let orderedRootIDs = rootIDs.filter { rootID in
            guard seenRootIDs.insert(rootID).inserted else { return false }
            guard let state = rootStatesByID[rootID] else { return true }
            let lifetime = RetainedRootLifetime(rootID: rootID, lifetimeID: state.lifetimeID)
            if preservingRetainedLifetimes, let presentation = rootPresentations[lifetime], presentation.isPresented {
                // A peer still displays this root. Marking it detached here would hide it from that peer's searches.
                return false
            }
            if preservingRetainedLifetimes,
               rootRetentionCounts[lifetime, default: 0] > 0 || rootPresentations[lifetime]?.blocksRemoval == true
            {
                deferredRootUnloads.insert(lifetime)
                return false
            }
            rootPresentations.removeValue(forKey: lifetime)
            deferredRootUnloads.remove(lifetime)
            return true
        }
        guard !orderedRootIDs.isEmpty else { return }

        var statesToUnload: [(rootID: UUID, state: RootState)] = []
        var codemapCleanupFlights: [CodemapCleanupFlight] = []
        var codemapCleanupIDs = Set<UUID>()
        var seededAuthorityFencesToRelease: [GitWorkspacePendingInitializationAuthorityFence] = []
        var seededAuthorityClaimsToRelease: [WorkspaceRootSeedServingAuthorityClaim] = []
        var repositoryExcludeObservationsToRelease: [GitWorkspaceMetadataMonitor.RetainToken] = []
        var ownershipResourcesReleasedByUnload = SessionWorktreeOwnershipRemoval()
        var invalidatedOwnershipTokens = Set<WorkspaceSessionWorktreeOwnershipToken>()
        for rootID in orderedRootIDs {
            unfinalizedLoadedRootIDs.remove(rootID)
            repositoryExcludeReconciliationTasks.removeValue(forKey: rootID)?.cancel()
            repositoryExcludeDirtyRoots.remove(rootID)
            if let observation = repositoryExcludeObservations.removeValue(forKey: rootID) {
                repositoryExcludeRootsByRepository[observation.repositoryKey]?.remove(rootID)
                if repositoryExcludeRootsByRepository[observation.repositoryKey]?.isEmpty == true {
                    repositoryExcludeRootsByRepository.removeValue(forKey: observation.repositoryKey)
                }
                repositoryExcludeObservationsToRelease.append(observation.token)
            }
            if let claim = publishedSeededAuthorityClaimsByRootID.removeValue(forKey: rootID) {
                seededAuthorityClaimsToRelease.append(claim)
                publishedSeededAuthorityFencesByRootID.removeValue(forKey: rootID)
            } else if let fence = publishedSeededAuthorityFencesByRootID.removeValue(forKey: rootID) {
                seededAuthorityFencesToRelease.append(fence)
            }
            publishedSeededAuthorityStatesByRootID.removeValue(forKey: rootID)
            let unavailablePath = rootStatesByID[rootID]?.root.standardizedFullPath ?? rootID.uuidString
            resumePublishedSeededAuthorityWaiters(
                rootID: rootID,
                error: WorkspaceSessionWorktreeOwnershipError.unavailableRoot(unavailablePath)
            )
            seededAuthorityPendingGenerationByRootID.removeValue(forKey: rootID)
            seededAuthorityReconciliationTasksByRootID.removeValue(forKey: rootID)?.cancel()
            explicitWatcherDemandRootIDs.remove(rootID)
            if let state = rootStatesByID[rootID] {
                let watcherKey = WatcherInfrastructureKey(rootID: rootID, lifetimeID: state.lifetimeID)
                explicitWatcherDemandGenerationByKey.removeValue(forKey: watcherKey)
            }
            if let state = rootStatesByID[rootID], state.root.kind == .sessionWorktree {
                let lifetimeKey = SessionWorktreeRootLifetimeKey(rootID: rootID, lifetimeID: state.lifetimeID)
                let ownershipTokens = (sessionWorktreeOwnershipTokensByRootLifetime[lifetimeKey] ?? [])
                    .union(sessionWorktreeReservationTokensByStandardizedPath[state.root.standardizedFullPath] ?? [])
                for token in ownershipTokens where invalidatedOwnershipTokens.insert(token).inserted {
                    latestSessionWorktreeOwnershipGenerationByOwnerID[token.ownerID, default: 0] &+= 1
                    if installedSessionWorktreeOwnershipTokenByOwnerID[token.ownerID] == token {
                        installedSessionWorktreeOwnershipTokenByOwnerID.removeValue(forKey: token.ownerID)
                    }
                    ownershipResourcesReleasedByUnload.append(removeSessionWorktreeOwnershipToken(token))
                }
            }
            if let flightState = scopedIngressBarrierFlightStatesByRootID.removeValue(forKey: rootID) {
                flightState.active?.task?.cancel()
                flightState.active?.join.complete(with: nil)
                flightState.pending?.join.complete(with: nil)
            }
            completedScopedIngressBarrierCutsByRootID.removeValue(forKey: rootID)
            if let state = rootStatesByID[rootID] {
                let watcherKey = WatcherInfrastructureKey(rootID: rootID, lifetimeID: state.lifetimeID)
                state.service.fseventRecoverySignal.clear()
                watcherPublisherAttachmentsByKey.removeValue(forKey: watcherKey)?.cancel()
                watcherInfrastructureFlightsByKey.removeValue(forKey: watcherKey)?.task.cancel()
            }
            publisherIngressCoordinator.closePublisherIngress(rootID: rootID)
            if rootStatesByID[rootID]?.root.kind == .sessionWorktree {
                sessionRootLifetimeClock.advance()
            }
            guard let state = rootStatesByID.removeValue(forKey: rootID) else { continue }
            // Close admission before teardown suspends. The load task can have
            // delivered its result while its independent cleanup is still pending.
            let path = state.root.standardizedFullPath
            unloadingRootPaths.insert(path)
            if let flight = rootLoadFlightsByPath[path],
               let identity = flight.completion.identity(),
               identity.rootID == rootID, identity.lifetimeID == state.lifetimeID
            {
                removeRootLoadFlight(standardizedPath: path, expectedFlightID: flight.id)
            }
            rootLifetimeTokensByID.removeValue(forKey: rootID)?.revoke()
            #if DEBUG
                automaticReusableSnapshotAdmissionResultsByRootIDForTesting.removeValue(forKey: rootID)
            #endif
            invalidateRootSeedSearchShadow(rootID: rootID)
            let rootEpoch = WorkspaceCodemapRootEpoch(
                rootID: rootID,
                rootLifetimeID: state.lifetimeID
            )
            codemapRootMutationFenceTokensByRootEpoch.removeValue(forKey: rootEpoch)
            let rootMutationWaiters = codemapRootMutationFenceWaitersByRootEpoch.removeValue(
                forKey: rootEpoch
            ) ?? [:]
            for continuation in rootMutationWaiters.values {
                continuation.resume()
            }
            let pathQuiescenceWaiters = codemapPathQuiescenceWaitersByRootEpoch.removeValue(
                forKey: rootEpoch
            ) ?? [:]
            for continuation in pathQuiescenceWaiters.values {
                continuation.resume()
            }
            codemapGraphIndexBuildReschedulePendingRootEpochs.remove(rootEpoch)
            codemapAgentRetryUptimesByRootEpoch.removeValue(forKey: rootEpoch)
            codemapSuspendedRootEpochs.remove(rootEpoch)
            codemapPauseRestoredRootEpochs.remove(rootEpoch)
            codemapResumeTransitionIDsByRootEpoch.removeValue(forKey: rootEpoch)
            codemapGraphAccountingByRootEpoch.removeValue(forKey: rootEpoch)
            codemapGraphIndexExecutionStatesByRootEpoch.removeValue(forKey: rootEpoch)
            codemapRootStatusCoverageBaselinesByRootEpoch.removeValue(forKey: rootEpoch)
            publishCodemapRootStatusesIfChanged()
            if let cleanup = detachCodemapSession(
                rootEpoch: rootEpoch,
                invalidationCommands: [.unload],
                graphInvalidationReason: .rootUnloaded
            ),
                codemapCleanupIDs.insert(cleanup.id).inserted
            {
                codemapCleanupFlights.append(cleanup)
            }
            codemapAuthorityGenerationsByRootEpoch.removeValue(forKey: rootEpoch)
            codemapGraphIndexInvalidationGenerationsByRootEpoch.removeValue(forKey: rootEpoch)
            // The detach above consumed any retained release for this epoch into the terminal
            // cleanup it returned. Dropping it here as well keeps a dead epoch from outliving its
            // lifetime in this map if some future detach path ever declines to capture it.
            codemapRetainedTerminalReleasesByRootEpoch.removeValue(forKey: rootEpoch)
            // The unload above cancelled and drained any recovery this epoch still owed a scan to.
            // Its requirement exists to keep replacement work off a retired inventory, and this
            // epoch will never serve again, so terminal cleanup is where it is discarded.
            codemapCatalogRecoveryRequirementsByRootEpoch.removeValue(forKey: rootEpoch)
            filesystemCodemapEvidenceByRootEpoch.removeValue(forKey: rootEpoch)
            let pathFenceTokenIDs = codemapPathFenceTokensByID.compactMap { entry in
                entry.value.rootEpoch == rootEpoch ? entry.key : nil
            }
            for tokenID in pathFenceTokenIDs {
                removeCodemapPathFenceToken(id: tokenID)
            }
            statesToUnload.append((rootID, state))
        }
        for claim in seededAuthorityClaimsToRelease {
            await claim.release()
        }
        for fence in seededAuthorityFencesToRelease {
            await worktreeSeedGitService.releasePendingInitializationAuthorityFence(fence)
        }
        for token in repositoryExcludeObservationsToRelease {
            await workspaceStateAuthority.releaseMetadataObservation(token)
        }
        guard !statesToUnload.isEmpty else { return }
        invalidatePathMatchSnapshot(
            affectedRootKinds: Set(statesToUnload.map(\.state.root.kind)),
            reason: .rootUnload,
            affectedRootIDs: Set(statesToUnload.map(\.rootID))
        )
        for entry in statesToUnload {
            for fileID in entry.state.fileIDsByRelativePath.values {
                searchContentInvalidationEpochsByFileID.removeValue(forKey: fileID)
            }
            removeSliceRebaseSources(rootID: entry.rootID, rootLifetimeID: entry.state.lifetimeID)
            await searchDecodedContentCache.invalidate(rootID: entry.rootID)
            await interactiveReadCache.invalidate(rootID: entry.rootID)
        }
        #if DEBUG
            let rootUnloadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let rootUnloadFolderCount = statesToUnload.reduce(0) { $0 + $1.state.folderIDsByRelativePath.count }
            let rootUnloadFileCount = statesToUnload.reduce(0) { $0 + $1.state.fileIDsByRelativePath.count }
            restorePerfRecorder.event(
                "store.rootUnload.begin",
                fields: [
                    "rootCount": "\(statesToUnload.count)",
                    "folderCount": "\(rootUnloadFolderCount)",
                    "fileCount": "\(rootUnloadFileCount)"
                ]
            )
            let detachStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif

        let unloadingPaths = statesToUnload.map(\.state.root.standardizedFullPath)
        #if DEBUG
            if let rootUnloadDidDetachHandler {
                await rootUnloadDidDetachHandler(unloadingPaths)
            }
        #endif

        let removedRootIDSet = Set(statesToUnload.map(\.rootID))
        rootLoadOrder.removeAll { removedRootIDSet.contains($0) }
        for entry in statesToUnload {
            let path = entry.state.root.standardizedFullPath
            guard rootIDsByStandardizedPath[path] == entry.rootID else { continue }
            rootIDsByStandardizedPath.removeValue(forKey: path)
            if rootLoadFlightsByPath[path] == nil {
                rootLoadConfigurationsByPath.removeValue(forKey: path)
            }
        }
        for entry in statesToUnload {
            publishSearchCatalogChangeEvent(WorkspaceSearchCatalogChangeEvent(
                rootID: entry.rootID,
                rootPath: entry.state.root.standardizedFullPath,
                rootLifetimeID: entry.state.lifetimeID,
                rootAppliedIndexGeneration: appliedIndexGenerationsByRootID[entry.rootID],
                kind: .rootUnloaded
            ))
        }
        #if DEBUG
            restorePerfRecorder.event(
                "store.rootUnload.detach",
                fields: [
                    "rootCount": "\(statesToUnload.count)",
                    "duration": detachStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            let stopWatchersStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif

        // Stop each detached service exactly once. The caller only waits through a bounded
        // completion latch; cancellation cannot interrupt synchronous FSEvents flush work.
        let detachedWatcherStops = startDetachedWatcherStops(statesToUnload)
        #if DEBUG
            if publisherIngressCoordinator.pendingPublisherIngressCount(rootIDs: removedRootIDSet) > 0,
               let publisherIngressWillWaitHandler
            {
                await publisherIngressWillWaitHandler(removedRootIDSet)
            }
        #endif
        let removedRootIDsInOrder = statesToUnload.map(\.rootID)
        async let publisherIngressReports = publisherIngressCoordinator.terminateClosedPublisherIngress(
            rootIDs: removedRootIDsInOrder,
            gracefulDrainTimeoutNanoseconds: unloadTerminationPolicy.publisherIngressGraceNanoseconds,
            sleep: unloadTerminationPolicy.sleep
        )
        let watcherStopReports = await awaitDetachedWatcherStops(detachedWatcherStops)
        let resolvedPublisherIngressReports = await publisherIngressReports
        let terminationDiagnostics = WorkspaceRootUnloadTerminationDiagnostics(
            publisherIngressReports: resolvedPublisherIngressReports,
            watcherStopReports: watcherStopReports
        )
        WorkspaceRootUnloadDiagnosticsLog.record(terminationDiagnostics)
        #if DEBUG
            if let rootUnloadTerminationDidCompleteHandler {
                await rootUnloadTerminationDidCompleteHandler(terminationDiagnostics)
            }
        #endif
        #if DEBUG
            restorePerfRecorder.event(
                "store.rootUnload.stopWatchers",
                fields: [
                    "rootCount": "\(statesToUnload.count)",
                    "duration": stopWatchersStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            let indexCleanupStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif

        for entry in statesToUnload {
            let rootID = entry.rootID
            let state = entry.state
            let discoverableFolderIDsByPath = state.folderIDsByRelativePath.filter { isDiscoverableFolderID($0.value) }
            let discoverableFileIDsByPath = state.fileIDsByRelativePath.filter { isDiscoverableFileID($0.value) }
            for folderID in state.folderIDsByRelativePath.values {
                managedOnlyFolderIDs.remove(folderID)
                if let folder = foldersByID.removeValue(forKey: folderID),
                   folderIDsByStandardizedFullPath[folder.standardizedFullPath] == folderID
                {
                    folderIDsByStandardizedFullPath.removeValue(forKey: folder.standardizedFullPath)
                }
            }
            for fileID in state.fileIDsByRelativePath.values {
                managedOnlyFileIDs.remove(fileID)
                if let file = filesByID.removeValue(forKey: fileID),
                   fileIDsByStandardizedFullPath[file.standardizedFullPath] == fileID
                {
                    fileIDsByStandardizedFullPath.removeValue(forKey: file.standardizedFullPath)
                }
            }
            let generation = nextAppliedIndexGeneration(forRootID: rootID)
            yieldAppliedIndexEvent(WorkspaceAppliedIndexBatchEvent(
                rootID: rootID,
                rootPath: state.root.standardizedFullPath,
                generation: generation,
                rootLifetimeID: state.lifetimeID,
                removedFileIDs: Array(discoverableFileIDsByPath.values),
                removedFolderIDs: Array(discoverableFolderIDsByPath.values),
                removedFilePaths: Array(discoverableFileIDsByPath.keys).sorted(),
                removedFolderPaths: Array(discoverableFolderIDsByPath.keys).sorted(),
                requiresFullResync: true,
                isRootUnload: true
            ))
            appliedIndexGenerationsByRootID.removeValue(forKey: rootID)
            catalogGenerationsByRootID.removeValue(forKey: rootID)
            fileExtensionSummariesByRootID.removeValue(forKey: rootID)
            rootCatalogShardWeakReferencesByRootID.removeValue(forKey: rootID)
            for (flightKey, flight) in inFlightCodemapGraphIndexCatalogShardBuilds
                where flightKey.rootEpoch.rootID == rootID
            {
                flight.task.cancel()
                inFlightCodemapGraphIndexCatalogShardBuilds.removeValue(forKey: flightKey)
            }
            pruneSessionCatalogGenerationStates(
                unloadedRootID: rootID,
                unloadedRootPath: state.root.standardizedFullPath
            )
            #if DEBUG
                publicationInvalidationHistoryByRootID.removeValue(forKey: rootID)
                scopedIngressBarrierLaunchCountsByRootID.removeValue(forKey: rootID)
                scopedIngressBarrierJoinCountsByRootID.removeValue(forKey: rootID)
                scopedIngressBarrierSuccessorCountsByRootID.removeValue(forKey: rootID)
                scopedIngressBarrierCoalescedSuccessorCountsByRootID.removeValue(forKey: rootID)
                scopedIngressBarrierCompletionCountsByRootID.removeValue(forKey: rootID)
                scopedIngressBarrierNoopCountsByRootID.removeValue(forKey: rootID)
                scopedIngressBarrierTotalWaitMillisecondsByRootID.removeValue(forKey: rootID)
                scopedIngressBarrierMaxWaitMillisecondsByRootID.removeValue(forKey: rootID)
                lastCompletedScopedIngressBarrierByRootID.removeValue(forKey: rootID)
                rootCrawlCountsByRootID.removeValue(forKey: rootID)
            #endif
        }

        #if DEBUG
            restorePerfRecorder.event(
                "store.rootUnload.indexCleanup",
                fields: [
                    "rootCount": "\(statesToUnload.count)",
                    "removedFolders": "\(rootUnloadFolderCount)",
                    "removedFiles": "\(rootUnloadFileCount)",
                    "duration": indexCleanupStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        for cleanup in codemapCleanupFlights {
            await cleanup.task.value
        }
        finishRootUnload(for: unloadingPaths)
        let removedLifetimeKeys = Set(statesToUnload.map {
            SessionWorktreeRootLifetimeKey(rootID: $0.rootID, lifetimeID: $0.state.lifetimeID)
        })
        let removedStandardizedPaths = Set(statesToUnload.map(\.state.root.standardizedFullPath))
        await cleanupOrphanedSessionWorktreeResources(SessionWorktreeOwnershipRemoval(
            ownedRoots: ownershipResourcesReleasedByUnload.ownedRoots.filter {
                !removedLifetimeKeys.contains(
                    SessionWorktreeRootLifetimeKey(rootID: $0.rootID, lifetimeID: $0.lifetimeID)
                )
            },
            reservedLoadFlights: ownershipResourcesReleasedByUnload.reservedLoadFlights.filter {
                !removedStandardizedPaths.contains($0.standardizedPath)
            }
        ))
        #if DEBUG
            restorePerfRecorder.event(
                "store.rootUnload.end",
                fields: [
                    "rootCount": "\(statesToUnload.count)",
                    "duration": rootUnloadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    func startDetachedWatcherStops(
        _ statesToUnload: [(rootID: UUID, state: RootState)]
    ) -> [DetachedWatcherStop] {
        statesToUnload.enumerated().map { index, entry in
            let completionLatch = WorkspaceRootUnloadCompletionLatch()
            let service = entry.state.service
            #if DEBUG
                let watcherStopWillBeginHandler = watcherStopWillBeginHandler
            #endif
            let task = Task.detached {
                #if DEBUG
                    if let watcherStopWillBeginHandler {
                        await watcherStopWillBeginHandler(entry.rootID)
                    }
                #endif
                await service.stopWatchingForChanges()
                completionLatch.complete()
            }
            return DetachedWatcherStop(
                index: index,
                rootID: entry.rootID,
                rootPath: entry.state.root.standardizedFullPath,
                completionLatch: completionLatch,
                task: task
            )
        }
    }

    func awaitDetachedWatcherStops(
        _ stops: [DetachedWatcherStop]
    ) async -> [WorkspaceRootWatcherStopReport] {
        await withTaskGroup(of: (Int, WorkspaceRootWatcherStopReport).self) { group in
            for stop in stops {
                group.addTask { [unloadTerminationPolicy] in
                    let outcome = await WorkspaceRootUnloadBoundedWait.waitForCompletion(
                        stop.completionLatch,
                        timeoutNanoseconds: unloadTerminationPolicy.watcherStopGraceNanoseconds,
                        sleep: unloadTerminationPolicy.sleep
                    )
                    if outcome != .completed {
                        stop.task.cancel()
                    }
                    return (
                        stop.index,
                        WorkspaceRootWatcherStopReport(
                            rootID: stop.rootID,
                            rootPath: stop.rootPath,
                            outcome: outcome,
                            graceNanoseconds: unloadTerminationPolicy.watcherStopGraceNanoseconds
                        )
                    )
                }
            }
            var reports: [(Int, WorkspaceRootWatcherStopReport)] = []
            for await report in group {
                reports.append(report)
            }
            return reports.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}
