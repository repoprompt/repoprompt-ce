import Foundation

@MainActor
final class WorkspaceActivityCoordinator {
    struct ActivationLease: Equatable {
        fileprivate let id: UUID
        fileprivate let workspaceID: UUID
    }

    struct DeletionLease: Equatable {
        fileprivate let id: UUID
        let workspaceIDs: Set<UUID>
    }

    struct DeletionClaim: Equatable {
        let lease: DeletionLease
        let blockedReasonsByWorkspaceID: [UUID: String]
    }

    private final class WeakWorkspaceManager {
        weak var value: WorkspaceManagerViewModel?

        init(_ value: WorkspaceManagerViewModel) {
            self.value = value
        }
    }

    private var workspaceManagersByOwnerID: [UUID: WeakWorkspaceManager] = [:]
    private var activationWorkspaceIDByLeaseID: [UUID: UUID] = [:]
    private var activationOwnerIDByLeaseID: [UUID: UUID] = [:]
    private var deletionLeaseIDByWorkspaceID: [UUID: UUID] = [:]
    private struct LaneRetirementClaim {
        let id: UUID
        var tabIDs: Set<UUID> = []
    }

    private var laneRetirementClaims: [UUID: LaneRetirementClaim] = [:]
    private let confirmedDeletionTimeout: Duration

    init(confirmedDeletionTimeout: Duration = .seconds(15)) {
        self.confirmedDeletionTimeout = confirmedDeletionTimeout
    }

    func register(ownerID: UUID, workspaceManager: WorkspaceManagerViewModel) {
        workspaceManagersByOwnerID[ownerID] = WeakWorkspaceManager(workspaceManager)
    }

    func unregister(ownerID: UUID) {
        workspaceManagersByOwnerID.removeValue(forKey: ownerID)
    }

    /// Includes the outgoing editor until a switch or the final close save has settled.
    /// Nonvisual session workspace projections never register with this coordinator.
    func hasPresentedComposeTab(workspaceID: UUID, tabIDs: Set<UUID>) -> Bool {
        workspaceManagersByOwnerID.values.contains { entry in
            entry.value?.hasPresentedComposeTab(workspaceID: workspaceID, tabIDs: tabIDs) == true
        }
    }

    func archiveTabsMatchPublishedEdits(workspaceID: UUID, tabs: [UUID: ComposeTabState]) -> Bool {
        !workspaceManagersByOwnerID.values.contains { entry in
            entry.value?.hasUnpublishedArchiveTabEdits(workspaceID: workspaceID, canonicalTabs: tabs) == true
        }
    }

    /// The workspace claim already excludes new activations. Reserve the exact carriers
    /// against selection in windows that already have this workspace open.
    func fenceLaneRetirementPresentation(workspaceID: UUID, tabIDs: Set<UUID>) -> Bool {
        guard var claim = laneRetirementClaims[workspaceID],
              !hasPresentedComposeTab(workspaceID: workspaceID, tabIDs: tabIDs)
        else { return false }
        claim.tabIDs = tabIDs
        laneRetirementClaims[workspaceID] = claim
        return true
    }

    func fencedComposeTabIDs(workspaceID: UUID) -> Set<UUID> {
        laneRetirementClaims[workspaceID]?.tabIDs ?? []
    }

    func isComposeTabFencedForRetirement(workspaceID: UUID, tabID: UUID) -> Bool {
        fencedComposeTabIDs(workspaceID: workspaceID).contains(tabID)
    }

    func isDeleting(workspaceID: UUID) -> Bool {
        deletionLeaseIDByWorkspaceID[workspaceID] != nil
    }

    func isOwnedByAnotherWindow(workspaceID: UUID, ownerID: UUID) -> Bool {
        if workspaceManagersByOwnerID.contains(where: { id, manager in
            id != ownerID && manager.value?.activeWorkspaceID == workspaceID
        }) {
            return true
        }
        return activationOwnerIDByLeaseID.contains { leaseID, otherOwnerID in
            otherOwnerID != ownerID && activationWorkspaceIDByLeaseID[leaseID] == workspaceID
                && workspaceManagersByOwnerID[otherOwnerID]?.value != nil
        }
    }

    func beginWindowActivation(workspaceID: UUID, ownerID: UUID, isSystemWorkspace: Bool) -> ActivationLease? {
        guard isSystemWorkspace || !isOwnedByAnotherWindow(workspaceID: workspaceID, ownerID: ownerID),
              let lease = beginActivation(workspaceID: workspaceID)
        else { return nil }
        if !isSystemWorkspace { activationOwnerIDByLeaseID[lease.id] = ownerID }
        return lease
    }

    /// Non-presentation work (such as Oracle calls) only excludes deletion.
    func beginActivation(workspaceID: UUID) -> ActivationLease? {
        guard deletionLeaseIDByWorkspaceID[workspaceID] == nil,
              laneRetirementClaims[workspaceID] == nil
        else { return nil }
        let lease = ActivationLease(id: UUID(), workspaceID: workspaceID)
        activationWorkspaceIDByLeaseID[lease.id] = workspaceID
        return lease
    }

    func endActivation(_ lease: ActivationLease) {
        guard activationWorkspaceIDByLeaseID[lease.id] == lease.workspaceID else { return }
        activationWorkspaceIDByLeaseID.removeValue(forKey: lease.id)
        activationOwnerIDByLeaseID.removeValue(forKey: lease.id)
    }

    func claimLaneRetirement(workspaceID: UUID) -> UUID? {
        guard deletionLeaseIDByWorkspaceID[workspaceID] == nil,
              laneRetirementClaims[workspaceID] == nil,
              !activationWorkspaceIDByLeaseID.values.contains(workspaceID)
        else { return nil }
        let claimID = UUID()
        laneRetirementClaims[workspaceID] = LaneRetirementClaim(id: claimID)
        return claimID
    }

    func hasLaneRetirementClaim(workspaceID: UUID) -> Bool {
        laneRetirementClaims[workspaceID] != nil
    }

    func releaseLaneRetirement(workspaceID: UUID, claimID: UUID) {
        guard laneRetirementClaims[workspaceID]?.id == claimID else { return }
        laneRetirementClaims.removeValue(forKey: workspaceID)
    }

    func claimDeletion(workspaceIDs: Set<UUID>) -> DeletionClaim {
        pruneReleasedWorkspaceManagers()
        let activeWorkspaceIDs = Set(workspaceManagersByOwnerID.values.compactMap { entry -> UUID? in
            guard let manager = entry.value, !manager.isPreparingForWindowClose else { return nil }
            return manager.activeWorkspaceID
        })
        let activatingWorkspaceIDs = Set(activationWorkspaceIDByLeaseID.values)
        let leaseID = UUID()
        var claimedWorkspaceIDs = Set<UUID>()
        var blockedReasonsByWorkspaceID: [UUID: String] = [:]

        for workspaceID in workspaceIDs {
            if activeWorkspaceIDs.contains(workspaceID) {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace is active in an open window."
            } else if activatingWorkspaceIDs.contains(workspaceID) {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace is being activated in another window."
            } else if deletionLeaseIDByWorkspaceID[workspaceID] != nil {
                blockedReasonsByWorkspaceID[workspaceID] = "Workspace deletion is already in progress."
            } else if laneRetirementClaims[workspaceID] != nil {
                blockedReasonsByWorkspaceID[workspaceID] = "A lane is being retired in this workspace."
            } else {
                deletionLeaseIDByWorkspaceID[workspaceID] = leaseID
                claimedWorkspaceIDs.insert(workspaceID)
            }
        }

        return DeletionClaim(
            lease: DeletionLease(id: leaseID, workspaceIDs: claimedWorkspaceIDs),
            blockedReasonsByWorkspaceID: blockedReasonsByWorkspaceID
        )
    }

    func releaseDeletion(_ lease: DeletionLease) {
        for workspaceID in lease.workspaceIDs where deletionLeaseIDByWorkspaceID[workspaceID] == lease.id {
            deletionLeaseIDByWorkspaceID.removeValue(forKey: workspaceID)
        }
    }

    /// A confirmed user deletion owns the targets before closing their presentations.
    /// Automatic cleanup continues to use the non-disruptive claim above.
    func claimConfirmedDeletion(workspaceIDs: Set<UUID>) async -> DeletionClaim {
        pruneReleasedWorkspaceManagers()
        let leaseID = UUID()
        var claimed = Set<UUID>()
        var failures: [UUID: String] = [:]
        let timeoutReason = "The workspace did not finish preparing for deletion before the timeout. Try deleting it again."
        let busyReason = "Workspace switch is in progress. Wait for it to finish and try deleting this workspace again."
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: confirmedDeletionTimeout)
        for workspaceID in workspaceIDs {
            if deletionLeaseIDByWorkspaceID[workspaceID] != nil {
                failures[workspaceID] = "Workspace deletion is already in progress."
            } else if laneRetirementClaims[workspaceID] != nil {
                failures[workspaceID] = "A lane is being retired in this workspace."
            } else {
                deletionLeaseIDByWorkspaceID[workspaceID] = leaseID
                claimed.insert(workspaceID)
            }
        }
        var cancellationTokensByWorkspaceID: [UUID: WorkspaceDeletionCancellationToken] = [:]
        for workspaceID in claimed {
            cancellationTokensByWorkspaceID[workspaceID] = WorkspaceDeletionCancellationToken(
                workspaceID: workspaceID
            )
        }
        defer {
            for cancellationToken in cancellationTokensByWorkspaceID.values {
                cancellationToken.cancel()
            }
        }
        let managers = workspaceManagersByOwnerID.values.compactMap(\.value).filter { !$0.isPreparingForWindowClose }
        for manager in managers {
            for workspaceID in claimed.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard failures[workspaceID] == nil else { continue }
                guard !Task.isCancelled, clock.now < deadline else {
                    failures[workspaceID] = timeoutReason
                    continue
                }
                if manager.activeWorkspaceSwitch?.targetWorkspaceID == workspaceID
                    || (manager.activeWorkspaceID == workspaceID && manager.isSwitchingWorkspace)
                {
                    failures[workspaceID] = busyReason
                    continue
                }
                guard let cancellationToken = cancellationTokensByWorkspaceID[workspaceID] else {
                    failures[workspaceID] = timeoutReason
                    continue
                }
                let outcome = await awaitBoundedDeletionOperation(
                    until: deadline,
                    cancellationToken: cancellationToken
                ) {
                    await manager.finishWorkspaceCreation(workspaceIDs: [workspaceID])
                    guard cancellationToken.isActive else { return }
                }
                if case .timedOut = outcome {
                    failures[workspaceID] = timeoutReason
                } else if manager.activeWorkspaceSwitch?.targetWorkspaceID == workspaceID
                    || (manager.activeWorkspaceID == workspaceID && manager.isSwitchingWorkspace)
                {
                    failures[workspaceID] = busyReason
                }
            }
        }
        // A switch can begin after preparation completes but before the activation wait. Recheck
        // the exact target before waiting so confirmed deletion never takes over that user action.
        for manager in managers {
            for workspaceID in claimed where failures[workspaceID] == nil {
                if manager.activeWorkspaceSwitch?.targetWorkspaceID == workspaceID
                    || (manager.activeWorkspaceID == workspaceID && manager.isSwitchingWorkspace)
                {
                    failures[workspaceID] = busyReason
                }
            }
        }
        // Existing activations must relinquish their leases before records can be removed.
        let pendingActivationWorkspaceIDs = Set(claimed.filter { failures[$0] == nil })
        while !pendingActivationWorkspaceIDs.isDisjoint(with: activationWorkspaceIDByLeaseID.values),
              !Task.isCancelled, clock.now < deadline
        {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            try? await Task.sleep(for: min(remaining, .milliseconds(20)))
        }
        for workspaceID in pendingActivationWorkspaceIDs.intersection(activationWorkspaceIDByLeaseID.values) {
            failures[workspaceID] = "The workspace did not finish cancelling its open operation. Try deleting it again."
        }
        if Task.isCancelled || clock.now >= deadline {
            for workspaceID in claimed where failures[workspaceID] == nil {
                failures[workspaceID] = timeoutReason
            }
        }
        for manager in managers {
            guard let workspaceID = manager.activeWorkspaceID,
                  claimed.contains(workspaceID), failures[workspaceID] == nil
            else { continue }
            guard !Task.isCancelled, clock.now < deadline else {
                failures[workspaceID] = timeoutReason
                continue
            }
            guard let cancellationToken = cancellationTokensByWorkspaceID[workspaceID] else {
                failures[workspaceID] = timeoutReason
                continue
            }
            let outcome = await awaitBoundedDeletionOperation(
                until: deadline,
                cancellationToken: cancellationToken
            ) {
                await manager.closeForConfirmedWorkspaceDeletion(
                    workspaceID: workspaceID,
                    deletionToken: cancellationToken
                )
            }
            if case let .completed(error) = outcome, let error {
                failures[workspaceID] = error
            } else if case .timedOut = outcome {
                failures[workspaceID] = timeoutReason
            }
        }
        if Task.isCancelled || clock.now >= deadline {
            for workspaceID in claimed where failures[workspaceID] == nil {
                failures[workspaceID] = timeoutReason
            }
        }
        // Some exact owners no longer have a manager. The existing workspace deletion lease
        // fences new activation while confirmed deletion joins their durable release.
        for workspaceID in claimed.sorted(by: { $0.uuidString < $1.uuidString }) where failures[workspaceID] == nil {
            guard deletionLeaseIDByWorkspaceID[workspaceID] == leaseID,
                  let token = cancellationTokensByWorkspaceID[workspaceID], token.isActive,
                  !Task.isCancelled, clock.now < deadline
            else {
                failures[workspaceID] = timeoutReason
                continue
            }
            let released = await AgentSessionRuntimeHost.drainRetainedHostsForWorkspaceDeletion(workspaceID: workspaceID, until: deadline) {
                self.deletionLeaseIDByWorkspaceID[workspaceID] == leaseID && token.isActive
            }
            if !released || deletionLeaseIDByWorkspaceID[workspaceID] != leaseID || !token.isActive || Task.isCancelled || clock.now >= deadline {
                failures[workspaceID] = "The workspace's Agent runtime has not finished saving and releasing its resources. Try deleting it again."
            }
        }
        for workspaceID in failures.keys {
            cancellationTokensByWorkspaceID[workspaceID]?.cancel()
        }
        for workspaceID in failures.keys where claimed.remove(workspaceID) != nil {
            if deletionLeaseIDByWorkspaceID[workspaceID] == leaseID {
                deletionLeaseIDByWorkspaceID.removeValue(forKey: workspaceID)
            }
        }
        return DeletionClaim(
            lease: DeletionLease(id: leaseID, workspaceIDs: claimed),
            blockedReasonsByWorkspaceID: failures
        )
    }

    private enum BoundedDeletionOperationResult<Value: Sendable> {
        case completed(Value)
        case timedOut
    }

    /// Runs one potentially uncooperative teardown step without allowing its late
    /// completion to continue the confirmed-delete sequence after the lease expires.
    private func awaitBoundedDeletionOperation<Value: Sendable>(
        until deadline: ContinuousClock.Instant,
        cancellationToken: WorkspaceDeletionCancellationToken,
        operation: @escaping @MainActor @Sendable () async -> Value
    ) async -> BoundedDeletionOperationResult<Value> {
        let clock = ContinuousClock()
        let remaining = clock.now.duration(to: deadline)
        guard !Task.isCancelled, remaining > .zero else {
            cancellationToken.cancel()
            return .timedOut
        }

        let (stream, continuation) = AsyncStream<BoundedDeletionOperationResult<Value>>.makeStream()
        let operationTask = Task { @MainActor in
            await continuation.yield(.completed(operation()))
            continuation.finish()
        }
        let outcome = await withTaskGroup(of: BoundedDeletionOperationResult<Value>.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next() ?? .timedOut
            }
            group.addTask {
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return .timedOut
                }
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        continuation.finish()

        switch outcome {
        case .completed:
            operationTask.cancel()
        case .timedOut:
            cancellationToken.cancel()
            operationTask.cancel()
        }
        return outcome
    }

    private func pruneReleasedWorkspaceManagers() {
        workspaceManagersByOwnerID = workspaceManagersByOwnerID.filter { $0.value.value != nil }
    }
}
