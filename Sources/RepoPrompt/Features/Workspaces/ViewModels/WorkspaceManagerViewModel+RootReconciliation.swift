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
        @MainActor
        final class RootPreloadGateForTesting {
            let windowID: Int
            let workspaceID: UUID
            let activationGeneration: UInt64
            let rootIndex: Int
            fileprivate let expectedPath: String
            private(set) var event: RootReconciliationTestEvent?
            var didHold: (@MainActor () -> Void)?
            var continuation: CheckedContinuation<Void, Never>?
            var released = false

            fileprivate init(windowID: Int, workspaceID: UUID, activationGeneration: UInt64, rootIndex: Int, expectedPath: String) {
                self.windowID = windowID
                self.workspaceID = workspaceID
                self.activationGeneration = activationGeneration
                self.rootIndex = rootIndex
                self.expectedPath = expectedPath
            }

            func hold(_ event: RootReconciliationTestEvent, path: String?) async {
                guard !released, self.event == nil, event.phase == .beforeLoad,
                      event.ticket.workspaceID == workspaceID,
                      event.ticket.activationGeneration == activationGeneration,
                      event.rootIndex == rootIndex, path == expectedPath else { return }
                // Bind once to the actual attempt; subsequent attempts cannot consume this gate.
                self.event = event
                didHold?()
                guard !released else { return }
                await withCheckedContinuation { continuation = $0 }
            }

            func release() {
                released = true
                didHold = nil
                let pending = continuation
                continuation = nil
                pending?.resume()
            }
        }

        var currentRootReconciliationTicketForTesting: WorkspaceRootReconciliationTicket? {
            rootOperationAttempt?.ticket
        }

        func armRootPreloadGateForTesting(windowID: Int, workspaceID: UUID, rootIndex: Int, expectedPath: String) throws -> RootPreloadGateForTesting {
            guard !rootReconciliationClosing, rootPreloadGateForTesting == nil,
                  domainWorkspaceAuthorityClient?.windowID == windowID, activeWorkspaceID == workspaceID,
                  rootIndex >= 0, let path = fileManager.workspaceRootIdentity(for: expectedPath)
            else {
                throw RootCheckpointFailureForTesting.scopeMismatch
            }
            let gate = RootPreloadGateForTesting(
                windowID: windowID,
                workspaceID: workspaceID,
                activationGeneration: rootActivationGeneration,
                rootIndex: rootIndex,
                expectedPath: path
            )
            rootPreloadGateForTesting = gate
            return gate
        }

        func clearRootPreloadGateForTesting() {
            rootPreloadGateForTesting?.release()
            rootPreloadGateForTesting = nil
        }

        /// Call with the action's ticket, without manufacturing a second reconciliation request.
        /// An unstable bracket is inconclusive. Saved-document assertions require verified file bytes.
        func captureRootCheckpointForTesting(windowID: Int, ticket: WorkspaceRootReconciliationTicket, expectedRepoPaths: [String]) async throws -> RootCheckpointForTesting {
            guard let client = domainWorkspaceAuthorityClient, client.windowID == windowID else { throw RootCheckpointFailureForTesting.scopeMismatch }
            let ready = try await awaitRootReconciliationCompletion(ticket: ticket)
            let expected = rootManifest(expectedRepoPaths)
            guard expected.invalidEntryCount == 0, !expected.orderedPaths.isEmpty else { throw RootCheckpointFailureForTesting.scopeMismatch }
            let catalogBefore = await client.snapshot()
            guard let canonical = await client.canonicalWorkspaceSnapshot(ticket.workspaceID),
                  let saved = await client.store.savedStateForTesting(ticket.workspaceID),
                  let model = workspace(withID: ticket.workspaceID) else { throw RootCheckpointFailureForTesting.unstable }
            let version = stateVersionByWorkspaceID[ticket.workspaceID, default: 0]
            let shells = fileManager.visibleRootShellProjections
            let url = canonical.document.fileURL
            let diskBytes = try await Task.detached(priority: .utility) { try Data(contentsOf: url) }.value
            let observation = await fileManager.workspaceFileContextStore.primaryRootReadinessObservation(orderedPaths: expected.orderedPaths)
            let diskAfter = try await Task.detached(priority: .utility) { try Data(contentsOf: url) }.value
            let observationAfter = await fileManager.workspaceFileContextStore.primaryRootReadinessObservation(orderedPaths: expected.orderedPaths)
            let savedAfter = await client.store.savedStateForTesting(ticket.workspaceID)
            let canonicalAfter = await client.canonicalWorkspaceSnapshot(ticket.workspaceID)
            let catalogAfter = await client.snapshot()
            try checkRootReadinessConsumer(ticket)
            guard catalogBefore.publicationSequence == catalogAfter.publicationSequence,
                  canonical == canonicalAfter, saved == savedAfter, diskBytes == diskAfter,
                  observation == observationAfter, workspace(withID: ticket.workspaceID) == model,
                  stateVersionByWorkspaceID[ticket.workspaceID, default: 0] == version,
                  fileManager.visibleRootShellProjections == shells else { throw RootCheckpointFailureForTesting.unstable }
            guard saved.revision == canonical.revisions.savedRevision,
                  DomainContentDigest.sha256(diskBytes) == saved.digest else { throw RootCheckpointFailureForTesting.savedBytesUnverified }
            let disk = try JSONDecoder().decode(WorkspaceModel.self, from: diskBytes)
            let expectedPaths = expected.orderedPaths
            return RootCheckpointForTesting(
                ticket: ticket,
                publicationSequence: catalogAfter.publicationSequence,
                workingRevision: canonical.revisions.workingRevision,
                savedRevision: saved.revision,
                rootIDs: ready.roots.map(\.id),
                expectedCount: expectedPaths.count,
                workingMatchesExpected: rootManifest(canonical.document.metadata.repoPaths) == expected,
                savedMatchesExpected: rootManifest(disk.repoPaths) == expected,
                managerMatchesExpected: rootManifest(model.repoPaths) == expected,
                storeMatchesExpected: observation.requestedRoots.map(\.standardizedFullPath) == expectedPaths &&
                    Set(observation.primaryRoots.map(\.standardizedFullPath)) == Set(expectedPaths) &&
                    observation.missingPaths.isEmpty && observation.wrongKindPaths.isEmpty && observation.nonqueryablePaths.isEmpty,
                shellsMatchExpected: shells.map(\.standardizedFullPath) == expectedPaths,
                exactIDsMatch: observation.requestedRoots == ready.roots && shells.map(\.id) == ready.roots.map(\.id),
                diskMatchesSaved: true
            )
        }

        var rootReconciliationStateForTesting: (attemptID: UUID?, waiterCount: Int, attemptStarts: Int, probeBatches: Int, hasPending: Bool, hasCompleted: Bool, outstandingProbes: Int) {
            (rootFlight?.id, rootWaiters.count, rootAttemptStartsForTesting, rootProbeBatchesForTesting, !pendingRootRequests.isEmpty, rootCompleted != nil, rootDirectoryProbe.outstandingCount)
        }
    #endif

    /// W4 feeds only accepted canonical intent here, not optimistic model overlays.
    func acceptRootReconciliationTarget(workspaceID: UUID, repoPaths: [String]) {
        guard !rootReconciliationClosing, workspace(withID: workspaceID) != nil else { return }
        let manifest = WorkspacePrimaryRootManifest(normalizedPaths: repoPaths.map { fileManager.workspaceRootIdentity(for: $0) })
        guard rootTargets[workspaceID]?.manifest != manifest else { return }
        // One monotonic scalar avoids tombstone history and prevents a removed/recreated
        // target with the same workspace ID from reviving an earlier ticket.
        rootIntentSequence += 1
        rootTargets[workspaceID] = RootTarget(manifest: manifest, generation: rootIntentSequence)
        invalidateRootReconciliation(workspaceID: workspaceID, reason: .staleInvocation)
        pendingRepoPathSyncWorkspaceIDs.insert(workspaceID)
    }

    /// Registration is synchronous and precedes the explicit edit's first suspension.
    func beginRootReconciliationEdit(workspaceID: UUID, operationID: UUID) {
        guard !rootReconciliationClosing else { return }
        rootEditBlocks[workspaceID, default: []].insert(operationID)
        if let flight = rootFlight, !flight.retiring, flight.request.ticket.workspaceID == workspaceID {
            var retry = flight.request
            retry.attemptID = UUID()
            for id in rootWaiters.keys where rootWaiters[id]?.attemptID == flight.id {
                rootWaiters[id]?.attemptID = retry.attemptID
            }
            if rootOperationAttempt?.id == flight.id {
                rootOperationAttempt = (retry.ticket, retry.attemptID)
            }
            retireRootFlight()
            // An edit block is not a root-intent change. Preserve queued operations
            // and their consumers until canonical acceptance invalidates the ticket.
            pendingRootRequests.insert(retry, at: 0)
            rootCompleted = nil
        }
    }

    func endRootReconciliationEdit(workspaceID: UUID, operationID: UUID) {
        rootEditBlocks[workspaceID]?.remove(operationID)
        if rootEditBlocks[workspaceID]?.isEmpty == true {
            rootEditBlocks.removeValue(forKey: workspaceID)
        }
        startPendingRootReconciliation()
    }

    /// Deletion settles consumers now; lifecycle cleanup is joined independently.
    func removeRootReconciliationTarget(workspaceID: UUID) {
        rootTargets.removeValue(forKey: workspaceID)
        rootEditBlocks.removeValue(forKey: workspaceID)
        pendingRepoPathSyncWorkspaceIDs.remove(workspaceID)
        invalidateRootReconciliation(workspaceID: workspaceID, reason: .workspaceUnavailable)
    }

    func rootActivationDidChange() {
        rootActivationGeneration += 1
        invalidateRootReconciliation(workspaceID: nil, reason: .staleInvocation)
        if let activeWorkspaceID {
            requestRootReconciliation(workspaceID: activeWorkspaceID)
        }
    }

    @discardableResult
    func performRequestRootReconciliation(workspaceID: UUID, allowsRefresh: Bool = false) -> WorkspaceRootReconciliationTicket? {
        guard !rootReconciliationClosing, let workspace = workspace(withID: workspaceID) else { return nil }
        if rootTargets[workspaceID] == nil {
            guard let accepted = canonicalRootStateByWorkspaceID[workspaceID]?.repoPaths
                ?? (domainWorkspaceAuthorityClient == nil || workspace.isEphemeral ? workspace.repoPaths : nil) else { return nil }
            acceptRootReconciliationTarget(workspaceID: workspaceID, repoPaths: accepted)
        }
        guard let target = rootTargets[workspaceID] else { return nil }
        let ticket = rootTicket(workspaceID: workspaceID, target: target)
        guard activeWorkspaceID == workspaceID else {
            pendingRepoPathSyncWorkspaceIDs.insert(workspaceID)
            return ticket
        }
        let attemptID = enqueueRootRequest(RootRequest(ticket: ticket, manifest: target.manifest, reconcile: true, allowsRefresh: allowsRefresh))
        rootOperationAttempt = (ticket, attemptID)
        return ticket
    }

    private func rootTicket(workspaceID: UUID, target: RootTarget) -> WorkspaceRootReconciliationTicket {
        WorkspaceRootReconciliationTicket(workspaceID: workspaceID, activationGeneration: rootActivationGeneration, rootIntentGeneration: target.generation)
    }

    private func rootRequestsCanShare(_ owned: RootRequest, _ requested: RootRequest) -> Bool {
        owned.ticket == requested.ticket &&
            owned.additionalDirectoryPaths == requested.additionalDirectoryPaths &&
            (owned.reconcile || !requested.reconcile) &&
            (!requested.allowsRefresh || owned.allowsRefresh) &&
            (owned.reconcile || owned.capturedRoots == requested.capturedRoots)
    }

    private func rootRequestsHaveSameOwnership(_ owned: RootRequest, _ requested: RootRequest) -> Bool {
        owned.ticket == requested.ticket && owned.manifest == requested.manifest
    }

    @discardableResult
    private func enqueueRootRequest(_ request: RootRequest) -> UUID {
        if let flight = rootFlight, !flight.retiring, rootRequestsCanShare(flight.request, request) {
            return flight.id
        }
        if let pending = pendingRootRequests.first(where: { rootRequestsCanShare($0, request) }) {
            return pending.attemptID
        }

        // Same-ticket observers are independent consumers. When their captured IDs,
        // provider directories, or reconcile requirements differ, preserve each request
        // in FIFO order rather than making interleaving act like a root change.
        let activeFlightRequest = rootFlight.flatMap { $0.retiring ? nil : $0.request }
        let existingRequests = pendingRootRequests + (activeFlightRequest.map { [$0] } ?? [])
        if let incompatibleOwner = existingRequests.first(where: { !rootRequestsHaveSameOwnership($0, request) }) {
            for pending in pendingRootRequests {
                settleRootWaiters(attemptID: pending.attemptID, result: .failure(rootFailure(.rootsChanging, manifest: pending.manifest)))
            }
            pendingRootRequests.removeAll()
            if let flight = rootFlight, !flight.retiring {
                settleRootWaiters(attemptID: flight.id, result: .failure(rootFailure(.rootsChanging, manifest: incompatibleOwner.manifest)))
                retireRootFlight()
            }
        }
        rootCompleted = nil
        pendingRootRequests.append(request)
        pendingRepoPathSyncWorkspaceIDs.insert(request.ticket.workspaceID)
        startPendingRootReconciliation()
        return request.attemptID
    }

    /// W4 calls after switch/refresh deferral, before removing pending membership.
    func resumePendingRootReconciliation() {
        startPendingRootReconciliation()
    }

    private func startPendingRootReconciliation() {
        guard !rootReconciliationClosing, rootFlight == nil, !isSwitchingWorkspace else { return }
        let requestIndex = isRefreshing
            ? pendingRootRequests.firstIndex(where: { $0.allowsRefresh })
            : pendingRootRequests.indices.first
        guard let requestIndex else { return }
        let request = pendingRootRequests[requestIndex]
        guard activeWorkspaceID == request.ticket.workspaceID,
              rootEditBlocks[request.ticket.workspaceID]?.isEmpty != false else { return }
        pendingRootRequests.remove(at: requestIndex)
        if !pendingRootRequests.contains(where: { $0.ticket.workspaceID == request.ticket.workspaceID }) {
            pendingRepoPathSyncWorkspaceIDs.remove(request.ticket.workspaceID)
        }
        let id = request.attemptID
        #if DEBUG
            rootAttemptStartsForTesting += 1
        #endif
        let task = Task { @MainActor [weak self] in
            // No strong manager local survives an awaited store, gate, probe or lifecycle step.
            let result: Result<WorkspacePrimaryRootSnapshot, Error>
            do {
                result = try await .success(Self.runRootAttempt(id: id, request: request, owner: { [weak self] in self }))
            } catch { result = .failure(error) }
            self?.finishRootAttempt(id: id, request: request, result: result)
        }
        rootFlight = RootFlight(id: id, request: request, task: task)
    }

    func rootFailure(_ reason: WorkspaceRootReadinessFailure.Reason, manifest: WorkspacePrimaryRootManifest? = nil, loaded: Int = 0, missing: Int? = nil) -> WorkspaceRootReadinessFailure {
        let count = manifest?.orderedPaths.count ?? 0
        return WorkspaceRootReadinessFailure(reason: reason, expectedCount: count, loadedCount: loaded, missingCount: missing ?? max(0, count - loaded))
    }

    private func checkRootTicket(_ ticket: WorkspaceRootReconciliationTicket) throws {
        guard !rootReconciliationClosing else { throw CancellationError() }
        guard workspace(withID: ticket.workspaceID) != nil, let target = rootTargets[ticket.workspaceID] else {
            throw rootFailure(.workspaceUnavailable)
        }
        if target.manifest.orderedPaths.isEmpty, target.manifest.invalidEntryCount == 0 {
            throw rootFailure(.emptyConfiguration, manifest: target.manifest)
        }
        guard target.manifest.invalidEntryCount == 0 else { throw rootFailure(.invalidConfiguration, manifest: target.manifest) }
        guard activeWorkspaceID == ticket.workspaceID else { throw rootFailure(.workspaceInactive, manifest: target.manifest) }
        guard rootTicket(workspaceID: ticket.workspaceID, target: target) == ticket else {
            throw rootFailure(.staleInvocation, manifest: target.manifest)
        }
    }

    private func checkRootReadinessConsumer(_ ticket: WorkspaceRootReconciliationTicket) throws {
        try Task.checkCancellation()
        try checkRootTicket(ticket)
        guard rootEditBlocks[ticket.workspaceID]?.isEmpty != false else {
            throw rootFailure(.rootsChanging, manifest: rootTargets[ticket.workspaceID]?.manifest)
        }
    }

    private func rootStepDependencies(id: UUID, request: RootRequest) throws -> (WorkspaceFilesViewModel, WorkspaceModel) {
        try checkRootTicket(request.ticket)
        try Task.checkCancellation()
        guard rootFlight?.id == id, rootFlight?.retiring == false,
              rootEditBlocks[request.ticket.workspaceID]?.isEmpty != false else { throw CancellationError() }
        return (fileManager, workspace(withID: request.ticket.workspaceID)!)
    }

    private static func runRootAttempt(
        id: UUID, request: RootRequest, owner: @MainActor () -> WorkspaceManagerViewModel?
    ) async throws -> WorkspacePrimaryRootSnapshot {
        func dependencies() throws -> (WorkspaceFilesViewModel, WorkspaceModel) {
            guard let manager = owner() else { throw CancellationError() }
            return try manager.rootStepDependencies(id: id, request: request)
        }
        #if DEBUG
            func gate(_ phase: RootReconciliationTestEvent.Phase, rootIndex: Int? = nil) async throws {
                _ = try dependencies()
                if let scopedGate = owner()?.rootPreloadGateForTesting {
                    let path = rootIndex.flatMap { request.manifest.orderedPaths.indices.contains($0) ? request.manifest.orderedPaths[$0] : nil }
                    await scopedGate.hold(RootReconciliationTestEvent(attemptID: id, ticket: request.ticket, phase: phase, rootIndex: rootIndex), path: path)
                    _ = try dependencies()
                }
                let hook = owner()?.rootReconciliationGateForTesting
                await hook?(RootReconciliationTestEvent(attemptID: id, ticket: request.ticket, phase: phase, rootIndex: rootIndex))
                _ = try dependencies()
            }
        #endif
        func probe(_ paths: [String]) async throws -> WorkspaceRootReadinessFailure.Availability? {
            _ = try dependencies()
            #if DEBUG
                owner()?.rootProbeBatchesForTesting += 1
                let injected = owner()?.rootProbeFailureForTesting
                let checkpoint = owner()?.rootDirectoryProbeCheckpointForTesting
            #else
                let checkpoint: WorkspaceRootDirectoryProbe.Checkpoint? = nil
            #endif
            guard let directoryProbe = owner()?.rootDirectoryProbe else { throw CancellationError() }
            let result: WorkspaceRootReadinessFailure.Availability?
            do {
                result = try await directoryProbe.run(
                    paths: paths,
                    attemptID: id,
                    checkpoint: checkpoint
                )
            } catch is WorkspaceRootDirectoryProbe.CapacityExceeded {
                throw WorkspaceRootReadinessFailure(
                    reason: .rootsChanging,
                    expectedCount: request.manifest.orderedPaths.count,
                    loadedCount: 0,
                    missingCount: request.manifest.orderedPaths.count
                )
            }
            _ = try dependencies()
            #if DEBUG
                try await gate(.probeResponse)
                return injected ?? result
            #else
                return result
            #endif
        }
        let (files, _) = try dependencies()
        let store = files.workspaceFileContextStore
        let paths = request.manifest.orderedPaths
        var observation = await store.primaryRootReadinessObservation(orderedPaths: paths)
        _ = try dependencies()
        #if DEBUG
            try await gate(.observationResponse)
        #endif
        func failure(_ reason: WorkspaceRootReadinessFailure.Reason) -> WorkspaceRootReadinessFailure {
            WorkspaceRootReadinessFailure(
                reason: reason,
                expectedCount: paths.count,
                loadedCount: observation.primaryRoots.count,
                missingCount: observation.missingPaths.count
            )
        }
        if let captured = request.capturedRoots, captured != observation.requestedRoots {
            throw failure(.staleInvocation)
        }
        guard observation.wrongKindPaths.isEmpty else { throw failure(.wrongRootKind) }
        if request.reconcile {
            let desired = Set(paths)
            for root in observation.primaryRoots where !desired.contains(root.standardizedFullPath) {
                _ = try dependencies()
                #if DEBUG
                    try await gate(.beforeUnload)
                #endif
                // Pin the observed lifetime: a shell-less actor root still unloads, and a
                // same-path replacement is left alone and reported as a stale invocation.
                let unload = await files.unloadRootFolder(root, kind: .primaryWorkspace)
                _ = try dependencies()
                if unload == .superseded { throw failure(.staleInvocation) }
            }
            let loaded = Set(observation.requestedRoots.map(\.standardizedFullPath))
            let shells = Set(files.visibleRootShellProjections.map(\.fullPath))
            for (index, path) in paths.enumerated() where !loaded.contains(path) || !shells.contains(path) {
                _ = try dependencies()
                #if DEBUG
                    try await gate(.beforeLoad, rootIndex: index)
                #endif
                let (_, currentWorkspace) = try dependencies()
                do {
                    try await files.loadFolder(at: URL(fileURLWithPath: path, isDirectory: true), for: currentWorkspace, freshStart: false)
                } catch {
                    _ = try dependencies()
                    let unavailable = try await probe([path])
                    _ = try dependencies()
                    throw failure(.rootsUnavailable(unavailable ?? .loadFailed))
                }
                _ = try dependencies()
            }
            _ = try dependencies()
            #if DEBUG
                try await gate(.beforeReorder)
            #endif
            files.reorderRootFolders(to: paths)
            observation = await store.primaryRootReadinessObservation(orderedPaths: paths)
            _ = try dependencies()
        }
        guard observation.wrongKindPaths.isEmpty else { throw failure(.wrongRootKind) }
        var seenProbePaths = Set<String>()
        let probePaths = (paths + request.additionalDirectoryPaths).filter { seenProbePaths.insert($0).inserted }
        let unavailable = try await probe(probePaths)
        _ = try dependencies()
        #if DEBUG
            try await gate(.beforeCompletion)
        #endif
        let finalObservation = await store.primaryRootReadinessObservation(orderedPaths: paths)
        _ = try dependencies()
        guard finalObservation.requestedRoots == observation.requestedRoots else { throw failure(.staleInvocation) }
        observation = finalObservation
        guard observation.wrongKindPaths.isEmpty else { throw failure(.wrongRootKind) }
        if let unavailable {
            throw failure(.rootsUnavailable(unavailable))
        }
        guard observation.missingPaths.isEmpty, observation.nonqueryablePaths.isEmpty,
              Set(observation.primaryRoots.map(\.standardizedFullPath)) == Set(paths) else { throw failure(.incompleteProjection) }
        return WorkspacePrimaryRootSnapshot(ticket: request.ticket, roots: observation.requestedRoots)
    }

    private func finishRootAttempt(id: UUID, request: RootRequest, result: Result<WorkspacePrimaryRootSnapshot, Error>) {
        guard let flight = rootFlight, flight.id == id else { return }
        rootFlight = nil
        #if DEBUG
            let outcome = switch result {
            case .success: "ready"
            case let .failure(failure as WorkspaceRootReadinessFailure): String(describing: failure.reason)
            case .failure: "cancelled"
            }
            print("ISSUE944 W3 attempt=\(id) workspace=\(request.ticket.workspaceID) activation=\(request.ticket.activationGeneration) intent=\(request.ticket.rootIntentGeneration) retired=\(flight.retiring) outcome=\(outcome)")
        #endif
        if !flight.retiring, !rootReconciliationClosing {
            rootCompleted = (id, request.ticket, result)
            settleRootWaiters(attemptID: id, result: result)
        }
        startPendingRootReconciliation()
    }

    private func retireRootFlight() {
        rootFlight?.retiring = true
        rootFlight?.task.cancel()
    }

    func invalidateRootReconciliation(workspaceID: UUID?, reason: WorkspaceRootReadinessFailure.Reason) {
        if workspaceID == nil || rootFlight?.request.ticket.workspaceID == workspaceID {
            retireRootFlight()
        }
        pendingRootRequests.removeAll { request in
            workspaceID == nil || request.ticket.workspaceID == workspaceID
        }
        if workspaceID == nil || rootCompleted?.ticket.workspaceID == workspaceID {
            rootCompleted = nil
        }
        if workspaceID == nil || rootOperationAttempt?.ticket.workspaceID == workspaceID {
            rootOperationAttempt = nil
        }
        for (id, waiter) in rootWaiters where workspaceID == nil || waiter.ticket.workspaceID == workspaceID {
            settleRootWaiter(id: id, result: .failure(rootFailure(reason)))
        }
    }

    /// Independent bounded admission. Timer/cancellation removes a continuation, never joins the worker.
    func awaitRootReconciliation(ticket: WorkspaceRootReconciliationTicket, deadline: ContinuousClock.Instant) async throws -> WorkspacePrimaryRootSnapshot {
        let snapshot = try await waitForRootReconciliation(ticket: ticket, deadline: deadline)
        try checkRootReadinessConsumer(ticket)
        return snapshot
    }

    /// Operation-owned lifecycle completion has no admission timeout; cancellation detaches only this consumer.
    func awaitRootReconciliationCompletion(ticket: WorkspaceRootReconciliationTicket) async throws -> WorkspacePrimaryRootSnapshot {
        let snapshot = try await waitForRootReconciliation(ticket: ticket, deadline: nil)
        try checkRootReadinessConsumer(ticket)
        return snapshot
    }

    private func waitForRootReconciliation(ticket: WorkspaceRootReconciliationTicket, attemptID requestedAttemptID: UUID? = nil, deadline: ContinuousClock.Instant?) async throws -> WorkspacePrimaryRootSnapshot {
        try Task.checkCancellation()
        try checkRootTicket(ticket)
        if let deadline, deadline <= .now {
            throw rootFailure(.rootsChanging, manifest: rootTargets[ticket.workspaceID]?.manifest)
        }
        guard let attemptID = requestedAttemptID ?? (rootOperationAttempt?.ticket == ticket ? rootOperationAttempt?.id : nil) else { throw rootFailure(.staleInvocation) }
        if let completed = rootCompleted, completed.attemptID == attemptID {
            return try completed.result.get()
        }
        guard rootFlight?.id == attemptID || pendingRootRequests.contains(where: { $0.attemptID == attemptID }) else {
            throw rootFailure(.staleInvocation)
        }
        let id = UUID()
        let snapshot: WorkspacePrimaryRootSnapshot = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = deadline.map { deadline in
                    Task { @MainActor [weak self] in
                        do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                        guard let self else { return }
                        settleRootWaiter(id: id, result: .failure(rootFailure(.rootsChanging, manifest: rootTargets[ticket.workspaceID]?.manifest)))
                    }
                }
                rootWaiters[id] = RootWaiter(attemptID: attemptID, ticket: ticket, continuation: continuation, timer: timer)
                #if DEBUG
                    rootReconciliationWaiterCountDidChangeForTesting?(rootWaiters.count)
                #endif
                if Task.isCancelled {
                    settleRootWaiter(id: id, result: .failure(CancellationError()))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.settleRootWaiter(id: id, result: .failure(CancellationError())) }
        }
        // Completion delivery and consumer resumption are distinct actor turns.
        try checkRootReadinessConsumer(ticket)
        return snapshot
    }

    private func settleRootWaiter(id: UUID, result: Result<WorkspacePrimaryRootSnapshot, Error>) {
        guard let waiter = rootWaiters.removeValue(forKey: id) else { return }
        waiter.timer?.cancel()
        removePendingValidationIfUnobserved(attemptID: waiter.attemptID)
        #if DEBUG
            rootReconciliationWaiterCountDidChangeForTesting?(rootWaiters.count)
        #endif
        waiter.continuation.resume(with: result)
    }

    private func removePendingValidationIfUnobserved(attemptID: UUID) {
        guard !rootWaiters.values.contains(where: { $0.attemptID == attemptID }),
              let index = pendingRootRequests.firstIndex(where: { $0.attemptID == attemptID && !$0.reconcile })
        else { return }
        let removed = pendingRootRequests.remove(at: index)
        if !pendingRootRequests.contains(where: { $0.ticket.workspaceID == removed.ticket.workspaceID }) {
            pendingRepoPathSyncWorkspaceIDs.remove(removed.ticket.workspaceID)
        }
        startPendingRootReconciliation()
    }

    private func settleRootWaiters(attemptID: UUID, result: Result<WorkspacePrimaryRootSnapshot, Error>) {
        for (id, waiter) in rootWaiters where waiter.attemptID == attemptID {
            settleRootWaiter(id: id, result: result)
        }
    }

    func readyPrimaryRootSnapshot(workspaceID: UUID, expectedRepoPaths: [String], deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(2))) async throws -> WorkspacePrimaryRootSnapshot {
        try Task.checkCancellation()
        guard !rootReconciliationClosing else { throw CancellationError() }
        guard let workspace = workspace(withID: workspaceID) else { throw rootFailure(.workspaceUnavailable) }
        // Presentation may outlive canonical deletion while its bridge publication is pending.
        // Only legacy/ephemeral workspaces may initialize authority from that presentation.
        if rootTargets[workspaceID] == nil, domainWorkspaceAuthorityClient != nil, !workspace.isEphemeral {
            throw rootFailure(.workspaceUnavailable)
        }
        let expected = WorkspacePrimaryRootManifest(normalizedPaths: expectedRepoPaths.map { fileManager.workspaceRootIdentity(for: $0) })
        if expected.orderedPaths.isEmpty, expected.invalidEntryCount == 0 {
            throw rootFailure(.emptyConfiguration, manifest: expected)
        }
        guard expected.invalidEntryCount == 0 else { throw rootFailure(.invalidConfiguration, manifest: expected) }
        if rootTargets[workspaceID] == nil {
            acceptRootReconciliationTarget(workspaceID: workspaceID, repoPaths: workspace.repoPaths)
        }
        guard let target = rootTargets[workspaceID] else { throw rootFailure(.workspaceUnavailable) }
        let ticket = rootTicket(workspaceID: workspaceID, target: target)
        try checkRootTicket(ticket)
        guard expected == target.manifest else { throw rootFailure(.staleInvocation, manifest: expected) }
        let attemptID = enqueueRootRequest(RootRequest(ticket: ticket, manifest: target.manifest, reconcile: true))
        rootOperationAttempt = (ticket, attemptID)
        let snapshot = try await waitForRootReconciliation(ticket: ticket, attemptID: attemptID, deadline: deadline)
        try checkRootReadinessConsumer(ticket)
        return snapshot
    }

    func validatePrimaryRootSnapshot(_ snapshot: WorkspacePrimaryRootSnapshot, additionalDirectoryPaths: [String] = []) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        try checkRootTicket(snapshot.ticket)
        guard let target = rootTargets[snapshot.ticket.workspaceID],
              snapshot.roots.map(\.standardizedFullPath) == target.manifest.orderedPaths else { throw rootFailure(.staleInvocation) }
        let directories = WorkspacePrimaryRootManifest(normalizedPaths: additionalDirectoryPaths.map { fileManager.workspaceRootIdentity(for: $0) })
        guard directories.invalidEntryCount == 0 else { throw rootFailure(.invalidConfiguration, manifest: target.manifest) }
        let attemptID = enqueueRootRequest(RootRequest(
            ticket: snapshot.ticket,
            manifest: target.manifest,
            reconcile: false,
            capturedRoots: snapshot.roots,
            additionalDirectoryPaths: directories.orderedPaths
        ))
        defer { removePendingValidationIfUnobserved(attemptID: attemptID) }
        let current = try await waitForRootReconciliation(ticket: snapshot.ticket, attemptID: attemptID, deadline: deadline)
        guard current.roots == snapshot.roots else { throw rootFailure(.staleInvocation, manifest: target.manifest) }
        try checkRootReadinessConsumer(snapshot.ticket)
    }

    func beginRootReconciliationShutdown() {
        #if DEBUG
            clearRootPreloadGateForTesting()
        #endif
        rootReconciliationClosing = true
        rootNotificationTasks.values.forEach { $0.cancel() }
        rootOperationAttempt = nil
        rootActivationGeneration += 1
        retireRootFlight()
        pendingRootRequests.removeAll()
        rootCompleted = nil
        pendingRepoPathSyncWorkspaceIDs.removeAll()
        rootTargets.removeAll()
        rootEditBlocks.removeAll()
        for id in rootWaiters.keys {
            settleRootWaiter(id: id, result: .failure(CancellationError()))
        }
    }

    func cancelRootReconciliationForLifecycleTransition() {
        // Claiming teardown changes ownership before activeWorkspaceID's later didSet.
        rootActivationGeneration += 1
        invalidateRootReconciliation(workspaceID: nil, reason: .staleInvocation)
    }

    /// Also used by W4's pre-teardown switch/refresh fence after invalidating old ownership.
    func awaitRootReconciliationShutdown() async {
        while let task = rootFlight?.task {
            await task.value
        }
        if rootReconciliationClosing {
            for task in rootNotificationTasks.values {
                await task.value
            }
        }
    }

    static let agentDeepLinkSwitchReason = "agentDeepLink"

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
        let healthGeneration = domainAuthorityHealthGeneration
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
            let canonical = try await WorkspaceFileDecodeCache.shared.documentPreparation.committedProjection(
                from: snapshot.document
            )
            guard !rootReconciliationClosing, workspaceIndex(for: workspaceID) != nil else { return }
            guard snapshot.revisions.workingRevision >= (domainWorkspaceRevisionsByID[workspaceID]?.workingRevision ?? 0),
                  snapshot.revisions.savedRevision >= (domainWorkspaceRevisionsByID[workspaceID]?.savedRevision ?? 0) else { return }
            let newerHealth = hasNewerConflictingDomainHealth(
                workspaceID: workspaceID, health: snapshot.health, since: healthGeneration
            )
            applyDomainAuthorityBaseline(
                workspaceID: workspaceID, revisions: snapshot.revisions, digest: snapshot.document.contentDigest,
                health: newerHealth ? nil : snapshot.health, catalogRevision: domainWorkspaceCatalogRevision
            )
            synchronizeDomainAuthorityIssueForActiveWorkspace(operation: "authority_projection")
            observeCanonicalRoots(canonical, revisions: snapshot.revisions)
        } catch { reportDomainProjectionFailure(error) }
    }
}
