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
    func abortSessionWorktreeOwnership(
        _ preparation: WorkspaceSessionWorktreeOwnershipPreparation
    ) async {
        #if DEBUG
            terminalizePendingReceiptConsumptionDecision(for: preparation.token)
        #endif
        guard !preparation.reusesInstalledOwnership,
              installedSessionWorktreeOwnershipTokenByOwnerID[preparation.token.ownerID] != preparation.token
        else { return }
        let resources = removeSessionWorktreeOwnershipToken(preparation.token)
        await cleanupOrphanedSessionWorktreeResources(resources)
    }

    package func releaseSessionWorktreeOwnership(
        ownerID: UUID, claimRelease: (@Sendable () -> Bool)? = nil
    ) async {
        // Conditional callers revoke or consume the permit off-actor. Once consumed, no
        // later acquisition can enter this store before the synchronous removal below.
        guard claimRelease?() != false else { return }
        latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID, default: 0] &+= 1
        installedSessionWorktreeOwnershipTokenByOwnerID.removeValue(forKey: ownerID)
        let tokens = sessionWorktreeOwnershipRecordsByToken.keys.filter { $0.ownerID == ownerID }
        var resources = SessionWorktreeOwnershipRemoval()
        for token in tokens {
            resources.append(removeSessionWorktreeOwnershipToken(token))
        }
        await cleanupOrphanedSessionWorktreeResources(resources)
    }

    package func currentSessionWorktreeOwnershipToken(
        ownerID: UUID
    ) -> WorkspaceSessionWorktreeOwnershipToken? {
        guard let generation = latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID],
              generation > 0
        else { return nil }
        return WorkspaceSessionWorktreeOwnershipToken(ownerID: ownerID, generation: generation)
    }

    @discardableResult
    package func releaseSessionWorktreeOwnership(
        ifOwnedBy token: WorkspaceSessionWorktreeOwnershipToken
    ) async -> Bool {
        // The latest generation also fences an in-flight preparation that has not installed yet.
        // A newer preparation belongs to a successor and must remain untouched.
        guard latestSessionWorktreeOwnershipGenerationByOwnerID[token.ownerID] == token.generation,
              installedSessionWorktreeOwnershipTokenByOwnerID[token.ownerID].map({
                  $0.generation <= token.generation
              }) ?? true
        else { return false }
        await releaseSessionWorktreeOwnership(ownerID: token.ownerID)
        return true
    }

    package func sessionWorktreeOwnershipCovers(
        ownerID: UUID,
        bindingFingerprint: String,
        physicalRootPaths: Set<String>
    ) -> Bool {
        guard let token = installedSessionWorktreeOwnershipTokenByOwnerID[ownerID],
              let record = sessionWorktreeOwnershipRecordsByToken[token],
              record.bindingFingerprint == bindingFingerprint,
              Set(record.roots.map(\.standardizedPhysicalPath)) == Set(physicalRootPaths.map {
                  StandardizedPath.absolute(($0 as NSString).expandingTildeInPath)
              }),
              sessionWorktreeOwnershipRecordIsCurrent(record)
        else { return false }
        return true
    }

    package func installedSessionWorktreeRoots(
        ownerID: UUID,
        bindingFingerprint: String,
        physicalRootPaths: Set<String>
    ) -> [WorkspaceRootRecord]? {
        guard sessionWorktreeOwnershipCovers(
            ownerID: ownerID,
            bindingFingerprint: bindingFingerprint,
            physicalRootPaths: physicalRootPaths
        ),
            let token = installedSessionWorktreeOwnershipTokenByOwnerID[ownerID],
            let record = sessionWorktreeOwnershipRecordsByToken[token]
        else { return nil }
        return record.roots.compactMap { rootStatesByID[$0.rootID]?.root }
    }

    package func validateSessionRootAuthorization(
        _ authorization: WorkspaceSessionRootAuthorization
    ) -> WorkspaceSessionRootAuthorizationMismatch? {
        sessionRootAuthorizationMismatch(authorization)
    }

    package func validateSessionRootAuthorizations(
        _ authorizations: [WorkspaceSessionRootAuthorization],
        requireOpenWatcherIngress: Bool = true,
        expectedVisibleRoots: Set<WorkspaceRootRef>? = nil
    ) -> WorkspaceSessionRootAuthorizationMismatch? {
        if let expectedVisibleRoots, Set(rootRefs(scope: .visibleWorkspace)) != expectedVisibleRoots {
            return .rootClaim
        }
        guard let first = authorizations.first else {
            return .token
        }
        let ownerID = first.sessionID
        let expectedGeneration = first.ownershipGeneration
        for authorization in authorizations {
            guard authorization.sessionID == ownerID else { return .token }
            guard authorization.ownershipGeneration == expectedGeneration else { return .generation }
        }
        guard let token = installedSessionWorktreeOwnershipTokenByOwnerID[ownerID] else {
            return .token
        }
        guard token.generation == expectedGeneration else {
            return .generation
        }
        guard let record = sessionWorktreeOwnershipRecordsByToken[token] else {
            return .token
        }
        guard sessionWorktreeOwnershipRecordIsCurrent(
            record,
            ownedBy: token,
            requireOpenWatcherIngress: requireOpenWatcherIngress
        ) else {
            return .rootClaim
        }
        for authorization in authorizations {
            guard let ownedRoot = record.roots.first(where: { $0.rootID == authorization.root.id }) else {
                return .rootID
            }
            guard ownedRoot.lifetimeID == authorization.lifetimeID else {
                return .lifetime
            }
            guard ownedRoot.standardizedPhysicalPath == authorization.root.standardizedFullPath else {
                return .path
            }
            guard let state = rootStatesByID[authorization.root.id] else {
                return .rootID
            }
            guard state.lifetimeID == authorization.lifetimeID else {
                return .lifetime
            }
            guard state.root.kind == .sessionWorktree else {
                return .kind
            }
            guard state.root.standardizedFullPath == authorization.root.standardizedFullPath else {
                return .path
            }
            let lifetimeKey = SessionWorktreeRootLifetimeKey(
                rootID: authorization.root.id,
                lifetimeID: authorization.lifetimeID
            )
            guard sessionWorktreeOwnershipTokensByRootLifetime[lifetimeKey]?.contains(token) == true else {
                return .rootClaim
            }
        }
        return nil
    }

    func sessionRootAuthorizationMismatch(
        _ authorization: WorkspaceSessionRootAuthorization
    ) -> WorkspaceSessionRootAuthorizationMismatch? {
        validateSessionRootAuthorizations([authorization], requireOpenWatcherIngress: true)
    }

    #if DEBUG
        enum SessionWorktreeOwnershipDrainDebugError: Error {
            case invalidExpectedPathDigests
        }

        package struct SessionWorktreeOwnershipDrainDebugSnapshot: Equatable {
            package let ownerID: UUID
            package let ownerGeneration: UInt64
            package let expectedPhysicalPathDigests: [String]
            package let actorEntryDelayNanoseconds: UInt64
            package let installedTokenCount: Int
            package let provisionalTokenCount: Int
            package let rootClaimCount: Int
            package let pathReservationCount: Int
            package let matchingLiveRootCount: Int
            package let matchingWatcherAttachmentCount: Int
            package let pendingSeededRootCount: Int
            package let pendingVisibilityWaiterCount: Int
            package let queuedPublicationCount: Int
            package let applyingPublicationCount: Int
            package let outstandingPublicationCount: Int
            package let publisherWaiterCount: Int
            package let unloadingRootCount: Int
            package let reservedLoadFlightCount: Int
            package let isDrained: Bool
        }

        struct SessionWorktreeOwnershipDebugSnapshot: Equatable {
            let installedOwnerCount: Int
            let provisionalOwnerCount: Int
            package let rootClaimCount: Int
            package let pathReservationCount: Int
            let explicitWatcherDemandCount: Int
            package let pendingSeededRootCount: Int
            package let pendingVisibilityWaiterCount: Int
        }

        package func sessionWorktreeOwnershipDrainSnapshotForTesting(
            ownerID: UUID,
            expectedPhysicalPathDigests: Set<String>,
            requestedAtNanoseconds: UInt64
        ) async throws -> SessionWorktreeOwnershipDrainDebugSnapshot {
            guard !expectedPhysicalPathDigests.isEmpty,
                  expectedPhysicalPathDigests.count <= 16,
                  expectedPhysicalPathDigests.allSatisfy({
                      $0.count == 64 && $0.allSatisfy(\.isHexDigit)
                  })
            else { throw SessionWorktreeOwnershipDrainDebugError.invalidExpectedPathDigests }

            let matchingCleanupTasks: [Task<Void, Never>] =
                sessionWorktreeOrphanLoadCleanupsByID.values.compactMap { cleanup in
                    guard cleanup.ownerID == ownerID,
                          expectedPhysicalPathDigests.contains(
                              Self.sessionWorktreePathDigest(cleanup.standardizedPath)
                          )
                    else { return nil }
                    return cleanup.task
                }
            if !matchingCleanupTasks.isEmpty {
                sessionWorktreeDrainLoadFlightWaiterCount += 1
                sessionWorktreeDrainDidEnterLoadFlightWaitHandler?()
                for task in matchingCleanupTasks {
                    await task.value
                }
                sessionWorktreeDrainLoadFlightWaiterCount -= 1
            }

            let entry = DispatchTime.now().uptimeNanoseconds
            let ownerTokens = Set(sessionWorktreeOwnershipRecordsByToken.keys.filter { $0.ownerID == ownerID })
            let installedToken = installedSessionWorktreeOwnershipTokenByOwnerID[ownerID]
            let installedTokenCount = installedToken.map { ownerTokens.contains($0) ? 1 : 0 } ?? 0
            let provisionalTokenCount = ownerTokens.count - installedTokenCount
            let rootClaimCount = sessionWorktreeOwnershipTokensByRootLifetime.values.reduce(0) {
                $0 + $1.intersection(ownerTokens).count
            }
            let pathReservationCount = sessionWorktreeReservationTokensByStandardizedPath.values.reduce(0) {
                $0 + $1.intersection(ownerTokens).count
            }
            let matchingLiveRootIDs: Set<UUID> = Set(rootStatesByID.compactMap { entry -> UUID? in
                let (rootID, state) = entry
                guard state.root.kind == .sessionWorktree,
                      expectedPhysicalPathDigests.contains(Self.sessionWorktreePathDigest(state.root.standardizedFullPath))
                else { return nil }
                return rootID
            })
            let matchingPending = pendingSeededRootsByID.values.filter {
                expectedPhysicalPathDigests.contains(Self.sessionWorktreePathDigest($0.standardizedPath))
            }
            var matchingIngressRootIDs = matchingLiveRootIDs
            matchingIngressRootIDs.formUnion(matchingPending.map(\.state.root.id))
            let matchingWatcherAttachmentCount = watcherPublisherAttachmentsByKey.keys.count {
                matchingIngressRootIDs.contains($0.rootID)
            }
            let pendingVisibilityWaiterCount = pendingSeededRootVisibilityWaitersByPath.reduce(0) {
                expectedPhysicalPathDigests.contains(Self.sessionWorktreePathDigest($1.key))
                    ? $0 + $1.value.count
                    : $0
            }
            let ingressSnapshots = matchingIngressRootIDs.map {
                publisherIngressCoordinator.debugSnapshot(rootID: $0)
            }
            let queuedPublicationCount = ingressSnapshots.reduce(0) { $0 + $1.queuedPublicationCount }
            let applyingPublicationCount = ingressSnapshots.reduce(0) { $0 + $1.applyingPublicationCount }
            let outstandingPublicationCount = ingressSnapshots.reduce(0) { $0 + $1.outstandingPublicationCount }
            let publisherWaiterCount = ingressSnapshots.reduce(0) { $0 + $1.waiterCount }
            let unloadingRootCount = unloadingRootPaths.count {
                expectedPhysicalPathDigests.contains(Self.sessionWorktreePathDigest($0))
            }
            let reservedLoadFlightCount = sessionWorktreeOrphanLoadCleanupsByID.values.count { cleanup in
                cleanup.ownerID == ownerID
                    && expectedPhysicalPathDigests.contains(
                        Self.sessionWorktreePathDigest(cleanup.standardizedPath)
                    )
            } + sessionWorktreeOrphanLoadCleanupOverflowCount
            let componentCounts = [
                installedTokenCount,
                provisionalTokenCount,
                rootClaimCount,
                pathReservationCount,
                matchingLiveRootIDs.count,
                matchingWatcherAttachmentCount,
                matchingPending.count,
                pendingVisibilityWaiterCount,
                queuedPublicationCount,
                applyingPublicationCount,
                outstandingPublicationCount,
                publisherWaiterCount,
                unloadingRootCount,
                reservedLoadFlightCount
            ]
            return SessionWorktreeOwnershipDrainDebugSnapshot(
                ownerID: ownerID,
                ownerGeneration: latestSessionWorktreeOwnershipGenerationByOwnerID[ownerID] ?? 0,
                expectedPhysicalPathDigests: expectedPhysicalPathDigests.sorted(),
                actorEntryDelayNanoseconds: entry >= requestedAtNanoseconds ? entry - requestedAtNanoseconds : 0,
                installedTokenCount: installedTokenCount,
                provisionalTokenCount: provisionalTokenCount,
                rootClaimCount: rootClaimCount,
                pathReservationCount: pathReservationCount,
                matchingLiveRootCount: matchingLiveRootIDs.count,
                matchingWatcherAttachmentCount: matchingWatcherAttachmentCount,
                pendingSeededRootCount: matchingPending.count,
                pendingVisibilityWaiterCount: pendingVisibilityWaiterCount,
                queuedPublicationCount: queuedPublicationCount,
                applyingPublicationCount: applyingPublicationCount,
                outstandingPublicationCount: outstandingPublicationCount,
                publisherWaiterCount: publisherWaiterCount,
                unloadingRootCount: unloadingRootCount,
                reservedLoadFlightCount: reservedLoadFlightCount,
                isDrained: componentCounts.allSatisfy { $0 == 0 }
            )
        }

        nonisolated static func sessionWorktreePathDigest(_ path: String) -> String {
            let standardized = StandardizedPath.absolute((path as NSString).expandingTildeInPath)
            return SHA256.hash(data: Data(standardized.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
        }

        func sessionWorktreeOwnershipDebugSnapshotForTesting() -> SessionWorktreeOwnershipDebugSnapshot {
            let installedTokens = Set(installedSessionWorktreeOwnershipTokenByOwnerID.values)
            return SessionWorktreeOwnershipDebugSnapshot(
                installedOwnerCount: installedTokens.count,
                provisionalOwnerCount: sessionWorktreeOwnershipRecordsByToken.keys.count(where: { !installedTokens.contains($0) }),
                rootClaimCount: sessionWorktreeOwnershipTokensByRootLifetime.values.reduce(0) { $0 + $1.count },
                pathReservationCount: sessionWorktreeReservationTokensByStandardizedPath.values.reduce(0) { $0 + $1.count },
                explicitWatcherDemandCount: explicitWatcherDemandRootIDs.count,
                pendingSeededRootCount: pendingSeededRootsByID.count,
                pendingVisibilityWaiterCount: pendingSeededRootVisibilityWaitersByPath.values.reduce(0) {
                    $0 + $1.count
                }
            )
        }
    #endif

    func sessionWorktreeOwnershipRecordIsCurrent(
        _ record: SessionWorktreeOwnershipRecord,
        ownedBy token: WorkspaceSessionWorktreeOwnershipToken? = nil,
        requireOpenWatcherIngress: Bool = true
    ) -> Bool {
        guard record.pendingSeededRootIDs.isEmpty else { return false }
        return sessionWorktreeVisibleRootsAreCurrent(
            record.roots,
            ownedBy: token,
            requireOpenWatcherIngress: requireOpenWatcherIngress
        )
    }

    func sessionWorktreeVisibleRootsAreCurrent(
        _ roots: [WorkspaceSessionWorktreeOwnedRoot],
        ownedBy token: WorkspaceSessionWorktreeOwnershipToken? = nil,
        requireOpenWatcherIngress: Bool = true
    ) -> Bool {
        roots.allSatisfy { root in
            guard let state = rootStatesByID[root.rootID],
                  state.lifetimeID == root.lifetimeID,
                  state.root.kind == .sessionWorktree,
                  state.root.standardizedFullPath == root.standardizedPhysicalPath
            else { return false }
            if requireOpenWatcherIngress {
                let watcherKey = WatcherInfrastructureKey(rootID: root.rootID, lifetimeID: root.lifetimeID)
                guard let attachment = watcherPublisherAttachmentsByKey[watcherKey],
                      publisherIngressCoordinator.isPublisherIngressOpen(attachment.subscription)
                else { return false }
            }
            let key = SessionWorktreeRootLifetimeKey(rootID: root.rootID, lifetimeID: root.lifetimeID)
            guard let owners = sessionWorktreeOwnershipTokensByRootLifetime[key], !owners.isEmpty else {
                return false
            }
            if let token, !owners.contains(token) {
                return false
            }
            return true
        }
    }

    func reserveSessionWorktreePaths(
        _ standardizedPaths: [String],
        for token: WorkspaceSessionWorktreeOwnershipToken
    ) {
        guard !standardizedPaths.isEmpty else { return }
        let paths = Set(standardizedPaths)
        sessionWorktreeReservedPathsByToken[token] = paths
        for path in paths {
            sessionWorktreeReservationTokensByStandardizedPath[path, default: []].insert(token)
        }
    }

    func registerSessionWorktreeReservationLoadFlight(
        _ flight: RootLoadFlight,
        standardizedPath: String,
        token: WorkspaceSessionWorktreeOwnershipToken
    ) {
        guard sessionWorktreeReservedPathsByToken[token]?.contains(standardizedPath) == true else { return }
        sessionWorktreeReservationLoadFlightsByToken[token, default: [:]][standardizedPath] = flight
    }

    func convertSessionWorktreeReservationToClaim(
        token: WorkspaceSessionWorktreeOwnershipToken,
        bindingFingerprint: String,
        preparedRoots: [WorkspaceSessionWorktreeOwnedRoot],
        ownedRoot: WorkspaceSessionWorktreeOwnedRoot
    ) throws {
        guard let record = sessionWorktreeOwnershipRecordsByToken[token],
              record.bindingFingerprint == bindingFingerprint,
              record.roots == Array(preparedRoots.dropLast()),
              preparedRoots.last == ownedRoot,
              sessionWorktreeReservedPathsByToken[token]?.contains(ownedRoot.standardizedPhysicalPath) == true,
              sessionWorktreeReservationTokensByStandardizedPath[
                  ownedRoot.standardizedPhysicalPath
              ]?.contains(token) == true
        else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }

        sessionWorktreeOwnershipRecordsByToken[token] = SessionWorktreeOwnershipRecord(
            bindingFingerprint: bindingFingerprint,
            roots: preparedRoots,
            pendingSeededRootIDs: record.pendingSeededRootIDs
        )
        let rootKey = SessionWorktreeRootLifetimeKey(
            rootID: ownedRoot.rootID,
            lifetimeID: ownedRoot.lifetimeID
        )
        sessionWorktreeOwnershipTokensByRootLifetime[rootKey, default: []].insert(token)
        if sessionWorktreeOwnershipTokensByRootLifetime[rootKey] != Set([token]) {
            invalidateRootSeedSearchShadow(rootID: ownedRoot.rootID)
        }
        removeSessionWorktreeReservation(
            standardizedPath: ownedRoot.standardizedPhysicalPath,
            token: token
        )
    }

    func registerPendingSessionWorktreeRoot(
        _ pendingID: WorkspacePendingSeededRootID,
        standardizedPath: String,
        token: WorkspaceSessionWorktreeOwnershipToken,
        bindingFingerprint: String
    ) throws {
        guard let record = sessionWorktreeOwnershipRecordsByToken[token],
              record.bindingFingerprint == bindingFingerprint,
              sessionWorktreeReservedPathsByToken[token]?.contains(standardizedPath) == true,
              sessionWorktreeReservationTokensByStandardizedPath[standardizedPath]?.contains(token) == true,
              !record.pendingSeededRootIDs.contains(pendingID)
        else {
            throw WorkspaceSessionWorktreeOwnershipError.staleUpdate
        }
        sessionWorktreeOwnershipRecordsByToken[token] = SessionWorktreeOwnershipRecord(
            bindingFingerprint: record.bindingFingerprint,
            roots: record.roots,
            pendingSeededRootIDs: record.pendingSeededRootIDs + [pendingID]
        )
    }

    func removeSessionWorktreeReservation(
        standardizedPath: String,
        token: WorkspaceSessionWorktreeOwnershipToken
    ) {
        sessionWorktreeReservationTokensByStandardizedPath[standardizedPath]?.remove(token)
        if sessionWorktreeReservationTokensByStandardizedPath[standardizedPath]?.isEmpty == true {
            sessionWorktreeReservationTokensByStandardizedPath.removeValue(forKey: standardizedPath)
        }
        sessionWorktreeReservedPathsByToken[token]?.remove(standardizedPath)
        sessionWorktreeReservationLoadFlightsByToken[token]?.removeValue(forKey: standardizedPath)
        if sessionWorktreeReservedPathsByToken[token]?.isEmpty == true {
            sessionWorktreeReservedPathsByToken.removeValue(forKey: token)
        }
        if sessionWorktreeReservationLoadFlightsByToken[token]?.isEmpty == true {
            sessionWorktreeReservationLoadFlightsByToken.removeValue(forKey: token)
        }
    }

    func removeSessionWorktreeOwnershipToken(
        _ token: WorkspaceSessionWorktreeOwnershipToken
    ) -> SessionWorktreeOwnershipRemoval {
        #if DEBUG
            terminalizePendingReceiptConsumptionDecision(for: token)
        #endif
        let record = sessionWorktreeOwnershipRecordsByToken.removeValue(forKey: token)
        let reservedPaths = sessionWorktreeReservedPathsByToken.removeValue(forKey: token) ?? []
        let reservedLoadFlightsByPath =
            sessionWorktreeReservationLoadFlightsByToken.removeValue(forKey: token) ?? [:]
        for path in reservedPaths {
            sessionWorktreeReservationTokensByStandardizedPath[path]?.remove(token)
            if sessionWorktreeReservationTokensByStandardizedPath[path]?.isEmpty == true {
                sessionWorktreeReservationTokensByStandardizedPath.removeValue(forKey: path)
            }
        }
        for root in record?.roots ?? [] {
            if rootSeedSearchShadowsByRootID[root.rootID]?.scope.token == token {
                invalidateRootSeedSearchShadow(rootID: root.rootID)
            }
            let key = SessionWorktreeRootLifetimeKey(rootID: root.rootID, lifetimeID: root.lifetimeID)
            sessionWorktreeOwnershipTokensByRootLifetime[key]?.remove(token)
            if sessionWorktreeOwnershipTokensByRootLifetime[key]?.isEmpty == true {
                sessionWorktreeOwnershipTokensByRootLifetime.removeValue(forKey: key)
            }
        }
        return SessionWorktreeOwnershipRemoval(
            ownedRoots: record?.roots ?? [],
            reservedLoadFlights: reservedLoadFlightsByPath.compactMap { path, flight in
                guard reservedPaths.contains(path) else { return nil }
                return SessionWorktreeReservedLoadFlight(
                    ownerID: token.ownerID,
                    standardizedPath: path,
                    flight: flight
                )
            },
            pendingSeededRootIDs: record?.pendingSeededRootIDs ?? []
        )
    }

    #if DEBUG
        func terminalizeReceiptConsumptionDecision(
            _ preparation: WorkspaceSessionWorktreeOwnershipPreparation
        ) {
            terminalizePendingReceiptConsumptionDecision(for: preparation.token)
        }

        func terminalizePendingReceiptConsumptionDecision(
            for token: WorkspaceSessionWorktreeOwnershipToken
        ) {
            guard let pendingDecision = pendingReceiptConsumptionDecisionByToken.removeValue(
                forKey: token
            ) else { return }
            WorkspaceContextStartupInstrumentation.recordReceiptConsumptionDecision(
                correlationID: pendingDecision.correlationID,
                decision: pendingDecision.decision
            )
        }
    #endif

    func scheduleOrphanedSessionWorktreeResourceCleanup(
        _ resources: SessionWorktreeOwnershipRemoval
    ) {
        guard !resources.ownedRoots.isEmpty || !resources.reservedLoadFlights.isEmpty
            || !resources.pendingSeededRootIDs.isEmpty
        else { return }
        Task { await cleanupOrphanedSessionWorktreeResources(resources) }
    }

    func cleanupOrphanedSessionWorktreeResources(
        _ resources: SessionWorktreeOwnershipRemoval
    ) async {
        await abortPendingSeededRoots(resources.pendingSeededRootIDs)
        await cleanupOrphanedSessionWorktreeRoots(resources.ownedRoots)
        scheduleOrphanedSessionWorktreeLoadFlightCleanup(resources.reservedLoadFlights)
    }

    func cleanupOrphanedSessionWorktreeRoots(
        _ roots: [WorkspaceSessionWorktreeOwnedRoot]
    ) async {
        var seen = Set<SessionWorktreeRootLifetimeKey>()
        for root in roots {
            let key = SessionWorktreeRootLifetimeKey(rootID: root.rootID, lifetimeID: root.lifetimeID)
            guard seen.insert(key).inserted,
                  isRootLifetimeCurrent(rootID: root.rootID, expectedLifetimeID: root.lifetimeID),
                  rootStatesByID[root.rootID]?.root.standardizedFullPath == root.standardizedPhysicalPath,
                  !hasAggregateWatcherDemand(rootID: root.rootID, lifetimeID: root.lifetimeID)
            else { continue }
            try? await reconcileAggregateWatcherDemand(rootID: root.rootID)
            guard isRootLifetimeCurrent(rootID: root.rootID, expectedLifetimeID: root.lifetimeID),
                  !hasAggregateWatcherDemand(rootID: root.rootID, lifetimeID: root.lifetimeID),
                  rootStatesByID[root.rootID]?.root.kind == .sessionWorktree,
                  rootStatesByID[root.rootID]?.root.standardizedFullPath == root.standardizedPhysicalPath
            else { continue }
            await unloadRoot(id: root.rootID)
        }
    }

    func scheduleOrphanedSessionWorktreeLoadFlightCleanup(
        _ reservations: [SessionWorktreeReservedLoadFlight]
    ) {
        var scheduledFlightIDs = Set<UUID>()
        for reservation in reservations where scheduledFlightIDs.insert(reservation.flight.id).inserted {
            #if DEBUG
                let cleanupID = UUID()
                let tracked = sessionWorktreeOrphanLoadCleanupsByID.count
                    < Self.maximumSessionWorktreeOrphanLoadCleanupRecords
                if !tracked {
                    sessionWorktreeOrphanLoadCleanupOverflowCount &+= 1
                }
                let task = Task { [weak self] in
                    guard let self else { return }
                    await self.completeOrphanedSessionWorktreeLoadFlightCleanup(
                        reservation,
                        cleanupID: tracked ? cleanupID : nil
                    )
                }
                if tracked {
                    sessionWorktreeOrphanLoadCleanupsByID[cleanupID] = SessionWorktreeOrphanLoadCleanup(
                        ownerID: reservation.ownerID,
                        standardizedPath: reservation.standardizedPath,
                        task: task
                    )
                }
            #else
                Task { [weak self] in
                    guard let self else { return }
                    await self.completeOrphanedSessionWorktreeLoadFlightCleanup(
                        reservation,
                        cleanupID: nil
                    )
                }
            #endif
        }
    }

    func completeOrphanedSessionWorktreeLoadFlightCleanup(
        _ reservation: SessionWorktreeReservedLoadFlight,
        cleanupID: UUID?
    ) async {
        if let root = try? await reservation.flight.task.value,
           let identity = reservation.flight.completion.identity(),
           root.id == identity.rootID
        {
            await cleanupOrphanedSessionWorktreeRoots([
                WorkspaceSessionWorktreeOwnedRoot(
                    rootID: identity.rootID,
                    lifetimeID: identity.lifetimeID,
                    standardizedPhysicalPath: reservation.standardizedPath
                )
            ])
        }
        #if DEBUG
            if let cleanupID {
                sessionWorktreeOrphanLoadCleanupsByID.removeValue(forKey: cleanupID)
            } else if sessionWorktreeOrphanLoadCleanupOverflowCount > 0 {
                sessionWorktreeOrphanLoadCleanupOverflowCount -= 1
            }
        #endif
    }

    func sessionWorktreeOwnerCount(rootID: UUID, lifetimeID: UUID) -> Int {
        sessionWorktreeOwnershipTokensByRootLifetime[
            SessionWorktreeRootLifetimeKey(rootID: rootID, lifetimeID: lifetimeID)
        ]?.count ?? 0
    }

    func hasAggregateWatcherDemand(rootID: UUID, lifetimeID: UUID) -> Bool {
        let hasPathReservation: Bool = if let state = rootStatesByID[rootID], state.lifetimeID == lifetimeID {
            sessionWorktreeReservationTokensByStandardizedPath[
                state.root.standardizedFullPath
            ]?.isEmpty == false
        } else {
            false
        }
        return explicitWatcherDemandRootIDs.contains(rootID)
            || sessionWorktreeOwnerCount(rootID: rootID, lifetimeID: lifetimeID) > 0
            || hasPathReservation
    }

    func reconcileAggregateWatcherDemand(rootID: UUID) async throws {
        guard let state = rootStatesByID[rootID] else {
            await waitForCurrentPublisherIngress(rootIDs: [rootID])
            return
        }
        if hasAggregateWatcherDemand(rootID: rootID, lifetimeID: state.lifetimeID) {
            try await ensureWatcherInfrastructure(state: state, rootID: rootID)
            return
        }
        let key = WatcherInfrastructureKey(rootID: rootID, lifetimeID: state.lifetimeID)
        state.service.fseventRecoverySignal.clear()
        watcherPublisherAttachmentsByKey.removeValue(forKey: key)?.cancel()
        publisherIngressCoordinator.closePublisherIngress(rootID: rootID)
        try await reconcileWatcherServiceState(state.service, rootID: rootID)
        await waitForCurrentPublisherIngress(rootIDs: [rootID])
    }

    func reconcileWatcherServiceState(_ service: FileSystemService, rootID: UUID) async throws {
        while true {
            let shouldWatch = publisherIngressCoordinator.hasOpenPublisherIngress(rootID: rootID)
            #if DEBUG
                if let watcherServiceStateWillReconcileHandler {
                    await watcherServiceStateWillReconcileHandler(rootID, shouldWatch)
                }
            #endif
            if shouldWatch {
                try await service.startWatchingForChanges()
            } else {
                await service.stopWatchingForChanges()
            }
            guard shouldWatch != publisherIngressCoordinator.hasOpenPublisherIngress(rootID: rootID) else { return }
        }
    }

    func waitForCurrentPublisherIngress(rootIDs: Set<UUID>) async {
        #if DEBUG
            if publisherIngressCoordinator.pendingPublisherIngressCount(rootIDs: rootIDs) > 0,
               let publisherIngressWillWaitHandler
            {
                await publisherIngressWillWaitHandler(rootIDs)
            }
        #endif
        await publisherIngressCoordinator.waitForCurrentPublisherIngress(rootIDs: rootIDs)
    }

    func yieldFileSystemDeltaEvent(_ event: WorkspaceFileSystemDeltaEvent) {
        for continuation in fileSystemDeltaContinuations.values {
            continuation.yield(event)
        }
    }

    func yieldAppliedIndexEvent(_ event: WorkspaceAppliedIndexBatchEvent) {
        // Canonical batches are the only delta authority for search shards. Raw FSEvents first
        // mutate the store indexes and can never patch a published shard directly.
        applyAppliedIndexEventToRootCatalogShard(event)
        if !event.isRootUnload {
            publishSearchCatalogChangeEvent(WorkspaceSearchCatalogChangeEvent(
                rootID: event.rootID,
                rootPath: event.rootPath,
                rootLifetimeID: event.rootLifetimeID,
                rootAppliedIndexGeneration: event.generation,
                kind: .appliedIndex
            ))
        }
        #if DEBUG
            Self.activePublicationInvalidationRecorder?.appliedIndexEventYieldCount += 1
        #endif
        for continuation in appliedIndexContinuations.values {
            continuation.yield(event)
        }
    }

    func publishSearchCatalogChangeEvent(_ event: WorkspaceSearchCatalogChangeEvent) {
        for subscription in searchCatalogChangeContinuations.values {
            subscription.continuation.yield(event.stamped(
                catalogGeneration: scopedSnapshotGeneration(scope: subscription.rootScope)
            ))
        }
    }

    func publishProjectionNeutralCatalogGenerationChange(root: WorkspaceRootRecord) {
        publishSearchCatalogChangeEvent(WorkspaceSearchCatalogChangeEvent(
            rootID: root.id,
            rootPath: root.standardizedFullPath,
            rootLifetimeID: rootStatesByID[root.id]?.lifetimeID,
            rootAppliedIndexGeneration: nil,
            kind: .generationAdvancedWithoutProjectionChange
        ))
    }

    func nextAppliedIndexGeneration(forRootID rootID: UUID) -> UInt64 {
        let next = (appliedIndexGenerationsByRootID[rootID] ?? 0) &+ 1
        appliedIndexGenerationsByRootID[rootID] = next
        return next
    }

    func replayObservedFileSystemDeltas(rootID: UUID, deltas: [FileSystemDelta]) async {
        guard let root = rootStatesByID[rootID]?.root else { return }
        await handleObservedFileSystemDeltas(deltas, root: root)
    }

    #if DEBUG
        func replayPublisherFileSystemDeltasForCodemapIndependenceTesting(
            rootID: UUID,
            deltas: [FileSystemDelta],
            servicePublicationSequence: UInt64
        ) async throws {
            let state = try state(for: rootID)
            let preparedDeltas = prepareObservedFileSystemDeltas(deltas, root: state.root)
            await applyPreparedIndexDeltas(
                rootID: rootID,
                deltas: preparedDeltas,
                expectedLifetimeID: state.lifetimeID,
                watcherAcceptedWatermark: nil,
                servicePublicationSequence: servicePublicationSequence,
                publicationCorrelation: nil,
                diagnosticRootToken: state.service.diagnosticRootToken
            )
        }

        /// Exercise canonical mutation/publication without disk probes or watcher
        /// scheduling in the measured interval. This actor-isolated scope never suspends.
        @discardableResult
        func applyIndexDeltasWithFakeDiskForTesting(rootID: UUID, deltas: [FileSystemDelta]) throws -> IndexDeltaPublicationWork {
            let root = try state(for: rootID).root
            let prepared = deltas.compactMap { FileSystemDeltaPreparation.prepare($0, inRoot: root.standardizedFullPath) }
            precondition(!indexDeltaPathsExistForTesting)
            indexDeltaPathsExistForTesting = true
            indexDeltaPublicationWorkForTesting = IndexDeltaPublicationWork()
            defer {
                indexDeltaPathsExistForTesting = false
                indexDeltaPublicationWorkForTesting = nil
            }
            applyPreparedIndexDeltaMutations(rootID: rootID, deltas: prepared)
            return indexDeltaPublicationWorkForTesting!
        }

        func replayFileSystemPublicationForInvalidationDiagnosticsForTesting(
            rootID: UUID,
            deltas: [FileSystemDelta]
        ) async throws -> PublicationInvalidationDebugSample {
            let root = try state(for: rootID).root
            let preparedDeltas = prepareObservedFileSystemDeltas(deltas, root: root)
            let recorder = await applyPreparedIndexDeltasRecordingInvalidations(
                rootID: rootID,
                deltas: preparedDeltas
            )
            return makePublicationInvalidationDebugSample(
                servicePublicationSequence: 0,
                watcherAcceptedWatermark: nil,
                recorder: recorder
            )
        }

        func publishSyntheticFileSystemDeltasForTesting(rootID: UUID, deltas: [FileSystemDelta]) async throws {
            let state = try state(for: rootID)
            await state.service.publishFileSystemDeltas(deltas, source: .syntheticMutation)
        }

        func publisherIngressCountForTesting(rootID: UUID) -> Int {
            publisherIngressCoordinator.pendingPublisherIngressCount(rootIDs: [rootID])
        }

        func rootWatcherIsActiveForTesting(rootID: UUID) async throws -> Bool {
            let state = try state(for: rootID)
            return await state.service.isWatchingForChangesForTesting()
        }

        func acceptWatcherPayloadForTesting(
            rootID: UUID,
            events: [(absolutePath: String, flags: FSEventStreamEventFlags, eventId: FSEventStreamEventId)],
            scheduleDrain: Bool = true
        ) async throws -> FileSystemWatcherIngressMailbox.Watermark? {
            let state = try state(for: rootID)
            return await state.service.acceptWatcherPayloadForTesting(events, scheduleDrain: scheduleDrain)
        }

        func appliedIngressSnapshotForTesting(rootID: UUID) -> WorkspaceFileSystemIngressCoordinator.AppliedSnapshot {
            publisherIngressCoordinator.appliedSnapshot(rootID: rootID)
        }

        func acceptedWatcherWatermarkForTesting(rootID: UUID) throws -> FileSystemWatcherIngressMailbox.Watermark {
            try state(for: rootID).service.captureAcceptedWatcherWatermark()
        }

        func publisherIngressDebugSnapshotForTesting(
            rootID: UUID
        ) -> WorkspaceFileSystemIngressCoordinator.DebugSnapshot {
            publisherIngressCoordinator.debugSnapshot(rootID: rootID)
        }

        func waitUntilPublisherIngressAppliedForTesting(
            rootID: UUID,
            servicePublicationSequence: UInt64
        ) async {
            await publisherIngressCoordinator.waitUntilApplied(
                rootID: rootID,
                servicePublicationSequence: servicePublicationSequence
            )
        }

        func catalogProjectionForTesting(rootID: UUID) -> (files: [WorkspaceFileRecord], folders: [WorkspaceFolderRecord], languages: [LanguageType], indexByID: [UUID: Int])? {
            guard let shard = publishedRootCatalogShardsByRootID[rootID] else { return nil }
            return (shard.projectionFiles.map(\.file), shard.folders, shard.projectionFiles.map(\.language), shard.projectionFileIndexByID)
        }

        func installProjectedPathSearchIndexForTesting(
            rootID: UUID,
            snapshot: WorkspaceRootReusableSnapshot,
            plan: WorkspaceRootTargetSeedPlanHandle,
            additionalChangedRelativePaths: FileSystemSeededInventoryChangedPaths = .empty
        ) -> Bool {
            guard let source = publishedRootCatalogShardsByRootID[rootID],
                  let index = WorkspaceSearchRootPathIndex(
                      identity: .init(
                          rootID: rootID,
                          lifetimeID: source.key.lifetimeID,
                          topologyGeneration: source.key.topologyGeneration
                      ),
                      root: source.root, projectedSnapshot: snapshot, projectedPlanHandle: plan,
                      additionalChangedRelativePaths: additionalChangedRelativePaths, entries: source.entries
                  ) else { return false }
            return installPathSearchIndexForTesting(rootID: rootID, index: index)
        }

        func installPathSearchIndexForTesting(rootID: UUID, index: WorkspaceSearchRootPathIndex) -> Bool {
            guard let source = publishedRootCatalogShardsByRootID[rootID],
                  index.identity == WorkspaceSearchRootPathIndexIdentity(
                      rootID: rootID, lifetimeID: source.key.lifetimeID, topologyGeneration: source.key.topologyGeneration
                  ),
                  index.entries.count == source.entries.count,
                  zip(index.entries, source.entries).allSatisfy({ previous, current in previous.isByteIdentical(to: current) })
            else { return false }
            let replacement = RootCatalogShard(
                key: source.key, root: source.root, files: source.files,
                precomputedProjectionFiles: source.projectionFiles, folders: source.folders,
                entries: source.entries, pathSearchIndex: index,
                appliedIndexGeneration: source.appliedIndexGeneration
            )
            searchCatalogSnapshotsByScope.removeAll()
            publishedRootCatalogShardsByRootID[rootID] = replacement
            registerPublishedRootCatalogShard(replacement, kind: .promotion)
            return true
        }

        func rootLifetimeIDForTesting(rootID: UUID) throws -> UUID {
            try state(for: rootID).lifetimeID
        }

        struct RootCatalogShardComparisonView {
            let lifetimeID: UUID
            let topologyGeneration: UInt64
            let root: WorkspaceRootRecord
            let files: [WorkspaceFileRecord]
            let folders: [WorkspaceFolderRecord]
            let entries: [WorkspaceSearchCatalogEntry]
            let projectionFiles: [WorkspaceFileRecord]
            let projectionLanguages: [String]
            let projectionFileIndexByID: [UUID: Int]
            let pathSearchIndex: WorkspaceSearchRootPathIndex?
            let appliedIndexGeneration: UInt64
        }

        static func comparisonView(_ shard: RootCatalogShard) -> RootCatalogShardComparisonView {
            RootCatalogShardComparisonView(
                lifetimeID: shard.key.lifetimeID,
                topologyGeneration: shard.key.topologyGeneration,
                root: shard.root,
                files: shard.files,
                folders: shard.folders,
                entries: shard.entries,
                projectionFiles: shard.projectionFiles.map(\.file),
                projectionLanguages: shard.projectionFiles.map(\.language.rawValue),
                projectionFileIndexByID: shard.projectionFileIndexByID,
                pathSearchIndex: shard.pathSearchIndex,
                appliedIndexGeneration: shard.appliedIndexGeneration
            )
        }

        func rootCatalogShardComparisonViewForTesting(rootID: UUID) -> RootCatalogShardComparisonView? {
            publishedRootCatalogShardsByRootID[rootID].map(Self.comparisonView)
        }

        static func comparisonKey(
            root: WorkspaceRootRecord,
            lifetimeID: UUID,
            topologyGeneration: UInt64
        ) -> RootCatalogShardKey {
            RootCatalogShardKey(
                canonicalConfigurationIdentity: RootCatalogCanonicalConfigurationIdentity(
                    canonicalPath: root.standardizedFullPath,
                    loadConfiguration: RootLoadConfiguration(
                        kind: root.kind,
                        gitignorePolicyIdentity: .current,
                        respectRepoIgnore: true,
                        respectCursorignore: true,
                        skipSymlinks: true,
                        enableHierarchicalIgnores: true
                    )
                ),
                rootID: root.id,
                lifetimeID: lifetimeID,
                topologyGeneration: topologyGeneration
            )
        }

        static func authoritativeRootCatalogShardForTesting(
            root: WorkspaceRootRecord,
            lifetimeID: UUID,
            topologyGeneration: UInt64,
            appliedIndexGeneration: UInt64,
            filesByID: [UUID: WorkspaceFileRecord],
            foldersByID: [UUID: WorkspaceFolderRecord],
            managedOnlyFileIDs: Set<UUID> = [],
            managedOnlyFolderIDs: Set<UUID> = [],
            requiresPathIndexes: Bool = true
        ) -> RootCatalogShardComparisonView {
            let key = comparisonKey(root: root, lifetimeID: lifetimeID, topologyGeneration: topologyGeneration)
            let components = buildAuthoritativeCatalogComponents(
                roots: [root],
                filesByID: filesByID,
                foldersByID: foldersByID,
                managedOnlyFileIDs: managedOnlyFileIDs,
                managedOnlyFolderIDs: managedOnlyFolderIDs
            )
            return comparisonView(makeAuthoritativeRootCatalogShard(
                root: root,
                key: key,
                components: components,
                appliedIndexGeneration: appliedIndexGeneration,
                makePathIndex: { entries in
                    requiresPathIndexes ? WorkspaceSearchRootPathIndex(
                        identity: WorkspaceSearchRootPathIndexIdentity(
                            rootID: key.rootID,
                            lifetimeID: key.lifetimeID,
                            topologyGeneration: key.topologyGeneration
                        ),
                        rootPath: root.standardizedFullPath,
                        entries: entries
                    ) : nil
                }
            ))
        }

        static func patchedRootCatalogShardForTesting(
            previous: RootCatalogShardComparisonView,
            root: WorkspaceRootRecord,
            event: WorkspaceAppliedIndexBatchEvent,
            filesByID: [UUID: WorkspaceFileRecord],
            foldersByID: [UUID: WorkspaceFolderRecord],
            fileIDsByPath: [String: UUID],
            folderIDsByPath: [String: UUID],
            managedOnlyFileIDs: Set<UUID> = [],
            managedOnlyFolderIDs: Set<UUID> = []
        ) -> (shard: RootCatalogShardComparisonView, logicalMutationCount: Int, changedFileIDs: Set<UUID>, work: RootCatalogPatchWork)? {
            guard !event.requiresFullResync, !event.isRootUnload,
                  let output = mergeRootCatalogShardRecords(
                      event: event,
                      root: root,
                      previousRoot: previous.root,
                      oldFiles: previous.files,
                      oldFolders: previous.folders,
                      filesByID: filesByID,
                      foldersByID: foldersByID,
                      fileIDsByPath: fileIDsByPath,
                      folderIDsByPath: folderIDsByPath,
                      managedOnlyFileIDs: managedOnlyFileIDs,
                      managedOnlyFolderIDs: managedOnlyFolderIDs
                  )
            else { return nil }
            let key = comparisonKey(
                root: root,
                lifetimeID: previous.lifetimeID,
                topologyGeneration: previous.topologyGeneration
            )
            let shard = makePatchedRootCatalogShard(
                root: root,
                key: key,
                builderOutput: output,
                previousPathSearchIndex: previous.pathSearchIndex,
                appliedIndexGeneration: event.generation
            )
            return (comparisonView(shard), output.logicalMutationCount, output.pathIndexChangedFileIDs, output.work)
        }

        func applyAppliedIndexEventToRootCatalogShardForTesting(
            _ event: WorkspaceAppliedIndexBatchEvent
        ) {
            applyAppliedIndexEventToRootCatalogShard(event)
        }

        func recordRootCatalogShardFallbackForTesting(
            rootID: UUID,
            lifetimeID: UUID,
            reason: RootCatalogShardFallbackReason
        ) {
            recordRootCatalogShardFallback(
                rootID: rootID,
                lifetimeID: lifetimeID,
                reason: reason
            )
        }

        func advanceRootCatalogTopologyGenerationForTesting(rootID: UUID) {
            catalogGenerationsByRootID[rootID, default: 0] &+= 1
        }

        func replayPublisherFileSystemPublicationForTesting(
            rootID: UUID,
            expectedLifetimeID: UUID,
            deltas: [FileSystemDelta],
            requiresFullResync: Bool = false
        ) async {
            guard let root = rootStatesByID[rootID]?.root else { return }
            await handleObservedFileSystemDeltas(
                deltas,
                root: root,
                expectedLifetimeID: expectedLifetimeID,
                requiresFullResync: requiresFullResync
            )
        }
    #endif

    func handleObservedPublisherFileSystemPublication(
        _ publication: FileSystemDeltaPublication,
        root: WorkspaceRootRecord,
        expectedLifetimeID: UUID,
        publicationCorrelation: EditFlowPerf.LifecycleCorrelation?,
        diagnosticRootToken: UUID
    ) async {
        #if DEBUG
            if let watcherSinkWillApplyHandler {
                await watcherSinkWillApplyHandler(root.id)
            }
        #endif
        guard isRootLifetimeCurrent(rootID: root.id, expectedLifetimeID: expectedLifetimeID) else { return }
        #if DEBUG
            WorkspaceApplyEditsRebaseProbeHooks.recordPublisherIngress(
                rootID: root.id,
                source: publication.source,
                deltas: publication.deltas
            )
        #endif
        if publication.source == .overflowRootRescan || publication.source == .recoveryFullResync {
            await invalidateRetainedSearchContentForRecoveryUncertainty(rootID: root.id)
            guard isRootLifetimeCurrent(rootID: root.id, expectedLifetimeID: expectedLifetimeID) else { return }
        }
        await handleObservedFileSystemDeltas(
            publication.deltas,
            root: root,
            expectedLifetimeID: expectedLifetimeID,
            publicationCorrelation: publicationCorrelation,
            diagnosticRootToken: diagnosticRootToken,
            watcherAcceptedWatermark: publication.watcherAcceptedWatermark,
            servicePublicationSequence: publication.servicePublicationSequence,
            requiresFullResync: publication.requiresFullResync
        )
    }

    func handleObservedFileSystemDeltas(
        _ deltas: [FileSystemDelta],
        root: WorkspaceRootRecord,
        expectedLifetimeID: UUID? = nil,
        publicationCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        diagnosticRootToken: UUID? = nil,
        watcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark? = nil,
        servicePublicationSequence: UInt64? = nil,
        requiresFullResync: Bool = false
    ) async {
        guard isRootLifetimeCurrent(rootID: root.id, expectedLifetimeID: expectedLifetimeID) else { return }
        for delta in deltas {
            guard await isDiscoveryFacingFileSystemDelta(delta, rootID: root.id) else { continue }
            guard isRootLifetimeCurrent(rootID: root.id, expectedLifetimeID: expectedLifetimeID) else { return }
            yieldFileSystemDeltaEvent(WorkspaceFileSystemDeltaEvent(
                rootID: root.id,
                rootPath: root.standardizedFullPath,
                delta: delta
            ))
        }
        let preparedDeltas = prepareObservedFileSystemDeltas(deltas, root: root)
        #if DEBUG
            await applyPreparedIndexDeltas(
                rootID: root.id,
                deltas: preparedDeltas,
                expectedLifetimeID: expectedLifetimeID,
                watcherAcceptedWatermark: watcherAcceptedWatermark,
                servicePublicationSequence: servicePublicationSequence,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                requiresFullResync: requiresFullResync
            )
        #else
            await applyPreparedIndexDeltas(
                rootID: root.id,
                deltas: preparedDeltas,
                expectedLifetimeID: expectedLifetimeID,
                servicePublicationSequence: servicePublicationSequence,
                publicationCorrelation: publicationCorrelation,
                diagnosticRootToken: diagnosticRootToken,
                requiresFullResync: requiresFullResync
            )
        #endif
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.WorkspaceIngress.storeCanonicalApplyCompleted,
            correlation: publicationCorrelation,
            EditFlowPerf.Dimensions(
                appliedCount: preparedDeltas.count,
                rootToken: diagnosticRootToken?.uuidString,
                ingressSequence: watcherAcceptedWatermark?.rawValue,
                barrierSequence: servicePublicationSequence
            )
        )
    }

    func prepareObservedFileSystemDeltas(
        _ deltas: [FileSystemDelta],
        root: WorkspaceRootRecord
    ) -> [PreparedFileSystemDelta] {
        FileSystemDeltaPreparation.coalesce(deltas, inRoot: root.standardizedFullPath)
            .compactMap { FileSystemDeltaPreparation.prepare($0, inRoot: root.standardizedFullPath) }
    }

    func isDiscoveryFacingFileSystemDelta(_ delta: FileSystemDelta, rootID: UUID) async -> Bool {
        guard let state = rootStatesByID[rootID] else { return false }
        switch delta {
        case let .fileAdded(relativePath):
            return await state.service.catalogEligibleRegularFileExists(relativePath: relativePath)
        case let .folderAdded(relativePath):
            return await state.service.catalogFolderIsDiscoverable(relativePath: relativePath)
        case let .fileRemoved(relativePath), let .fileModified(relativePath, _):
            guard let file = file(rootID: rootID, relativePath: relativePath) else { return false }
            return isDiscoverableFileID(file.id)
        case let .folderRemoved(relativePath), let .folderModified(relativePath, _):
            guard let folder = folder(rootID: rootID, relativePath: relativePath) else { return false }
            return isDiscoverableFolderID(folder.id)
        }
    }

    package func files(inRoot rootID: UUID) -> [WorkspaceFileRecord] {
        #if DEBUG
            filesInRootRequestCountForTesting += 1
        #endif
        guard let state = rootStatesByID[rootID] else { return [] }
        return state.fileIDsByRelativePath.values
            .filter(isDiscoverableFileID)
            .compactMap { filesByID[$0] }
            .sorted { $0.standardizedRelativePath < $1.standardizedRelativePath }
    }

    /// Matches roots() + files(inRoot:) membership, including hidden and system
    /// roots. Read only the catalog-owned summaries; never materialize a catalog
    /// shard or enumerate files as a side effect of token accounting.
    package func allLoadedFileExtensions() -> Set<String> {
        var extensions = Set<String>()
        for rootID in rootLoadOrder {
            if let summary = fileExtensionSummariesByRootID[rootID],
               summary.generation == catalogGenerationsByRootID[rootID]
            {
                extensions.formUnion(summary.extensions)
            } else if let state = rootStatesByID[rootID] {
                // Seeded publication can expose a root before its first catalog
                // generation advance. Its inventory is already built by indexing.
                extensions.formUnion(state.fileExtensionCounts.keys)
            }
        }
        return extensions
    }

    package func file(id fileID: UUID) -> WorkspaceFileRecord? {
        guard isDiscoverableFileID(fileID) else { return nil }
        return filesByID[fileID]
    }

    struct LoadedRootReusableSnapshotCurrentness {
        let rootID: UUID
        let lifetimeID: UUID
        let standardizedPath: String
        let catalogGeneration: UInt64
        let appliedIndexGeneration: UInt64
        let acceptedWatcherWatermark: UInt64
        let acceptedServicePublicationSequence: UInt64
    }

    func loadedRootReusableSnapshotCurrentness(
        _ currentness: LoadedRootReusableSnapshotCurrentness
    ) -> WorkspaceRootReusableSnapshotCoordinator.CurrentnessValidation {
        guard let state = rootStatesByID[currentness.rootID],
              state.lifetimeID == currentness.lifetimeID,
              state.root.standardizedFullPath == currentness.standardizedPath
        else {
            return .stale(.loadedRootOwnerStale)
        }
        guard catalogGenerationsByRootID[currentness.rootID] == currentness.catalogGeneration,
              appliedIndexGenerationsByRootID[currentness.rootID] == currentness.appliedIndexGeneration
        else {
            return .stale(.loadedRootCatalogStale)
        }
        guard state.service.captureAcceptedWatcherWatermark().rawValue == currentness.acceptedWatcherWatermark else {
            return .stale(.loadedRootWatcherStale)
        }
        let ingress = publisherIngressCoordinator.appliedSnapshot(rootID: currentness.rootID)
        guard ingress.acceptedServicePublicationSequence == currentness.acceptedServicePublicationSequence,
              ingress.appliedServicePublicationSequence >= currentness.acceptedServicePublicationSequence,
              ingress.appliedWatcherWatermark.rawValue >= currentness.acceptedWatcherWatermark
        else {
            return .stale(.loadedRootWatcherStale)
        }
        return .current
    }

    func loadedRootCatalogBatchEvidence(
        currentness: LoadedRootReusableSnapshotCurrentness,
        relativePaths: [String],
        service: FileSystemService,
        expectedPolicyIdentity: WorkspaceRootCatalogPolicyIdentity
    ) async -> WorkspaceRootReusableSnapshotCoordinator.CatalogBatchEvidenceResult {
        switch loadedRootReusableSnapshotCurrentness(currentness) {
        case .current:
            break
        case let .stale(cause):
            return .stale(cause)
        }
        guard let state = rootStatesByID[currentness.rootID], state.service === service,
              let exactPaths = WorkspaceRootByteExactPathSet(relativePaths, rejectExactDuplicates: true)
        else { return .stale(.loadedRootOwnerStale) }
        var discoverableByPath: [WorkspaceRootByteExactPathKey: Bool] = [:]
        discoverableByPath.reserveCapacity(exactPaths.count)
        for path in exactPaths.sortedKeys {
            discoverableByPath[path] = state.fileIDsByRelativePath[path.value]
                .map(isDiscoverableFileID) ?? false
        }
        guard let evidence = await service.catalogProjectionEvidence(
            forCommittedRegularPaths: exactPaths
        ) else { return .stale(.loadedRootCatalogStale) }
        switch loadedRootReusableSnapshotCurrentness(currentness) {
        case .current:
            break
        case let .stale(cause):
            return .stale(cause)
        }
        guard evidence.policyIdentity == expectedPolicyIdentity,
              Set(evidence.dispositionsByRelativePath.keys) == exactPaths.keys
        else { return .stale(.loadedRootCatalogStale) }
        for (path, disposition) in evidence.dispositionsByRelativePath {
            let discoverable = discoverableByPath[path] == true
            switch (discoverable, disposition) {
            case (true, .searchableRegularFile), (false, .policyIgnoredRegularFile):
                break
            case (true, _), (false, _):
                return .catalogMismatch
            }
        }
        return .evidence(evidence)
    }

    package func admitReusableSnapshotForLoadedRoot(
        rootID: UUID,
        expectedStandardizedPath: String,
        prefixControlEvidenceCacheMode: GitPrefixControlEvidenceCacheMode = .bypassReadAndAdmission
    ) async throws -> WorkspaceRootReusableSnapshotCoordinator.ObservationResult {
        guard !Task.isCancelled else {
            return .failed(.init(stage: .loadedRootValidation, cause: .cancelled))
        }
        guard let initialState = rootStatesByID[rootID],
              initialState.root.standardizedFullPath == expectedStandardizedPath
        else {
            return .failed(.init(stage: .loadedRootValidation, cause: .loadedRootOwnerStale))
        }
        let initialLifetimeID = initialState.lifetimeID
        let rootRef = WorkspaceRootRef(
            id: initialState.root.id,
            name: initialState.root.name,
            fullPath: initialState.root.standardizedFullPath
        )
        let ingressSamples = await {
            #if DEBUG
                let span = WorkspacePreparationInstrumentation.currentRecorder?
                    .beginPhase(.loadedRootIngressFence)
                defer { span?.end() }
            #endif
            return await awaitAppliedIngress(rootRefs: [rootRef])
        }()
        guard !Task.isCancelled else {
            return .failed(.init(stage: .initialCurrentness, cause: .cancelled))
        }
        guard ingressSamples.count == 1,
              let ingressSample = ingressSamples.first,
              ingressSample.rootID == rootID,
              ingressSample.rootPath == expectedStandardizedPath
        else {
            return .failed(.init(stage: .initialCurrentness, cause: .loadedRootWatcherStale))
        }
        guard let state = rootStatesByID[rootID],
              state.lifetimeID == initialLifetimeID,
              state.root.standardizedFullPath == expectedStandardizedPath
        else {
            return .failed(.init(stage: .initialCurrentness, cause: .loadedRootOwnerStale))
        }
        guard let catalogGeneration = catalogGenerationsByRootID[rootID],
              let appliedIndexGeneration = appliedIndexGenerationsByRootID[rootID]
        else {
            return .failed(.init(stage: .initialCurrentness, cause: .loadedRootCatalogStale))
        }

        let acceptedWatcherWatermark = state.service.captureAcceptedWatcherWatermark().rawValue
        let ingress = publisherIngressCoordinator.appliedSnapshot(rootID: rootID)
        guard ingressSample.appliedWatcherWatermark >= acceptedWatcherWatermark,
              ingressSample.appliedServicePublicationSequence >= ingress.acceptedServicePublicationSequence,
              ingress.appliedWatcherWatermark.rawValue >= acceptedWatcherWatermark,
              ingress.appliedServicePublicationSequence >= ingress.acceptedServicePublicationSequence
        else {
            return .failed(.init(stage: .initialCurrentness, cause: .loadedRootWatcherStale))
        }

        let currentness = LoadedRootReusableSnapshotCurrentness(
            rootID: rootID,
            lifetimeID: initialLifetimeID,
            standardizedPath: expectedStandardizedPath,
            catalogGeneration: catalogGeneration,
            appliedIndexGeneration: appliedIndexGeneration,
            acceptedWatcherWatermark: acceptedWatcherWatermark,
            acceptedServicePublicationSequence: ingress.acceptedServicePublicationSequence
        )
        switch loadedRootReusableSnapshotCurrentness(currentness) {
        case .current:
            break
        case let .stale(cause):
            return .failed(.init(stage: .initialCurrentness, cause: cause))
        }
        let rootURL = URL(fileURLWithPath: expectedStandardizedPath).standardizedFileURL
        let service = state.service
        let catalogPolicyIdentity = await {
            #if DEBUG
                let span = WorkspacePreparationInstrumentation.currentRecorder?
                    .beginPhase(.loadedRootPolicySnapshot)
                defer { span?.end() }
            #endif
            return await service.currentWorkspaceRootCatalogPolicyIdentity()
        }()

        let result = await rootReusableSnapshotCoordinator.observeStreamedAuthoritativeFullLoad(
            rootURL: rootURL,
            catalogPolicyIdentity: catalogPolicyIdentity,
            prefixControlEvidenceCacheMode: prefixControlEvidenceCacheMode,
            catalogBatchEvidenceProvider: { [weak self] relativePaths in
                guard let self else { return .stale(.loadedRootOwnerStale) }
                return await loadedRootCatalogBatchEvidence(
                    currentness: currentness,
                    relativePaths: relativePaths,
                    service: service,
                    expectedPolicyIdentity: catalogPolicyIdentity
                )
            },
            currentnessValidator: { [weak self] in
                guard let self else { return .stale(.loadedRootOwnerStale) }
                return await loadedRootReusableSnapshotCurrentness(currentness)
            }
        )
        guard case let .admitted(snapshotIdentity) = result else {
            return result
        }
        #if DEBUG
            let finalCurrentnessSpan = WorkspacePreparationInstrumentation.currentRecorder?
                .beginPhase(.finalLoadedRootCurrentness)
            defer { finalCurrentnessSpan?.end() }
        #endif
        if Task.isCancelled {
            await workspaceStateAuthority.revokeReusableSnapshotAdmissions(
                snapshotIdentity: snapshotIdentity
            )
            return .failed(.init(stage: .finalLoadedRootCurrentness, cause: .cancelled))
        }
        switch loadedRootReusableSnapshotCurrentness(currentness) {
        case .current:
            return result
        case let .stale(cause):
            await workspaceStateAuthority.revokeReusableSnapshotAdmissions(
                snapshotIdentity: snapshotIdentity
            )
            return .failed(.init(stage: .finalLoadedRootCurrentness, cause: cause))
        }
    }

    package func folders(inRoot rootID: UUID) -> [WorkspaceFolderRecord] {
        guard let state = rootStatesByID[rootID] else { return [] }
        return state.folderIDsByRelativePath.values
            .filter(isDiscoverableFolderID)
            .compactMap { foldersByID[$0] }
            .sorted { $0.standardizedRelativePath < $1.standardizedRelativePath }
    }

    package func appliedIndexRecordLookup(
        rootID: UUID,
        fileIDs: [UUID],
        folderIDs: [UUID]
    ) -> WorkspaceAppliedIndexRecordLookup? {
        #if DEBUG
            appliedIndexRecordLookupRequestCountForTesting += 1
            appliedIndexRecordLookupRequestedRecordCountForTesting += fileIDs.count + folderIDs.count
        #endif
        guard publishedSeededAuthorityIsQueryable(rootID: rootID),
              let state = rootStatesByID[rootID]
        else { return nil }

        var matchingFilesByID: [UUID: WorkspaceFileRecord] = [:]
        matchingFilesByID.reserveCapacity(fileIDs.count)
        for fileID in fileIDs {
            guard let record = filesByID[fileID],
                  record.rootID == rootID,
                  state.fileIDsByRelativePath[record.standardizedRelativePath] == fileID,
                  isDiscoverableFileID(fileID),
                  filesByID[fileID] == record
            else { continue }
            matchingFilesByID[fileID] = record
        }

        var matchingFoldersByID: [UUID: WorkspaceFolderRecord] = [:]
        matchingFoldersByID.reserveCapacity(folderIDs.count)
        for folderID in folderIDs {
            guard let record = foldersByID[folderID],
                  record.rootID == rootID,
                  state.folderIDsByRelativePath[record.standardizedRelativePath] == folderID,
                  isDiscoverableFolderID(folderID),
                  foldersByID[folderID] == record
            else { continue }
            matchingFoldersByID[folderID] = record
        }

        return WorkspaceAppliedIndexRecordLookup(
            root: state.root,
            generation: appliedIndexGenerationsByRootID[rootID] ?? 0,
            filesByID: matchingFilesByID,
            foldersByID: matchingFoldersByID
        )
    }

    package func appliedIndexRootSnapshot(rootID: UUID) -> WorkspaceAppliedIndexRootSnapshot? {
        #if DEBUG
            appliedIndexRootSnapshotRequestCountForTesting += 1
        #endif
        guard publishedSeededAuthorityIsQueryable(rootID: rootID),
              let root = rootStatesByID[rootID]?.root
        else { return nil }
        return WorkspaceAppliedIndexRootSnapshot(
            root: root,
            generation: appliedIndexGenerationsByRootID[rootID] ?? 0,
            files: files(inRoot: rootID),
            folders: folders(inRoot: rootID)
        )
    }

    package struct ReadFileAutoSelectionCatalogValidationSnapshot: Equatable {
        package let visibleCatalogGeneration: UInt64
        package let rootScopeCatalogGeneration: UInt64
        package let rootScopeAvailability: WorkspaceLookupRootScopeAvailability
    }

    package func readFileAutoSelectionCatalogValidationSnapshot(
        rootScope: WorkspaceLookupRootScope
    ) -> ReadFileAutoSelectionCatalogValidationSnapshot {
        ReadFileAutoSelectionCatalogValidationSnapshot(
            visibleCatalogGeneration: scopedSnapshotGeneration(scope: .visibleWorkspace),
            rootScopeCatalogGeneration: scopedSnapshotGeneration(scope: rootScope),
            rootScopeAvailability: rootScopeAvailability(rootScope)
        )
    }

    package func catalogGeneration(rootScope: WorkspaceLookupRootScope = .visibleWorkspace) -> UInt64 {
        scopedSnapshotGeneration(scope: rootScope)
    }

    package func catalogDiagnostics(rootScope: WorkspaceLookupRootScope = .visibleWorkspace) -> WorkspaceCatalogDiagnostics {
        let roots = rootsForPathLookup(scope: rootScope)
        let allowedRootIDs = Set(roots.map(\.id))
        let folderCount = foldersByID.values.reduce(into: 0) { count, folder in
            if allowedRootIDs.contains(folder.rootID), isDiscoverableFolderID(folder.id) { count += 1 }
        }
        let fileCount = filesByID.values.reduce(into: 0) { count, file in
            if allowedRootIDs.contains(file.rootID), isDiscoverableFileID(file.id) { count += 1 }
        }
        return WorkspaceCatalogDiagnostics(
            generation: scopedSnapshotGeneration(scope: rootScope),
            rootScope: rootScope,
            rootCount: roots.count,
            folderCount: folderCount,
            fileCount: fileCount
        )
    }

    func withStoreBackedSearchAccess<T>(
        searchMode: SearchMode,
        admissionClass: BroadSearchAdmissionClass?,
        operation: @Sendable (FileSearchActor) async throws -> T
    ) async throws -> T {
        try await storeBackedSearchLane.withSearchAccess(
            searchMode: searchMode,
            admissionClass: admissionClass,
            operation: operation
        )
    }

    package func sessionBoundRootScopeValidationSnapshot(
        _ rootScope: WorkspaceLookupRootScope,
        expectedPhysicalRoots: [WorkspaceRootRef]
    ) -> WorkspaceSessionRootLifetimeSnapshot? {
        guard !expectedPhysicalRoots.isEmpty else { return nil }
        var expectedPathByID: [UUID: String] = [:]
        var expectedIDByPath: [String: UUID] = [:]
        for expectedRoot in expectedPhysicalRoots {
            let path = expectedRoot.standardizedFullPath
            if let existingPath = expectedPathByID[expectedRoot.id], existingPath != path {
                return nil
            }
            if let existingID = expectedIDByPath[path], existingID != expectedRoot.id {
                return nil
            }
            guard let currentRoot = rootStatesByID[expectedRoot.id]?.root,
                  currentRoot.kind == .sessionWorktree,
                  currentRoot.standardizedFullPath == path,
                  rootIDsByStandardizedPath[path] == expectedRoot.id
            else { return nil }
            expectedPathByID[expectedRoot.id] = path
            expectedIDByPath[path] = expectedRoot.id
        }
        let expectedPaths = Set(expectedIDByPath.keys)
        let requestedMatches: Bool
        switch rootScope {
        case let .sessionBoundWorkspace(_, requestedPhysicalRootPaths):
            requestedMatches = Set(requestedPhysicalRootPaths.map {
                StandardizedPath.absolute(($0 as NSString).expandingTildeInPath)
            }) == expectedPaths
        case let .validatedSessionBoundWorkspace(canonicalRoots, requestedPhysicalRoots, _):
            let requestedValidation = WorkspaceLookupRootSelectorValidator.validate(
                canonicalRoots: canonicalRoots,
                physicalRoots: requestedPhysicalRoots
            )
            let expectedValidation = WorkspaceLookupRootSelectorValidator.validate(
                canonicalRoots: [],
                physicalRoots: Set(expectedPhysicalRoots)
            )
            if case let .valid(requestedSelector) = requestedValidation,
               case let .valid(expectedSelector) = expectedValidation
            {
                requestedMatches = requestedSelector.physicalRootPathsByID
                    == expectedSelector.physicalRootPathsByID
            } else {
                requestedMatches = false
            }
        case .visibleWorkspace, .visibleWorkspacePlusGitData, .allLoaded, .allLoadedExcludingGitData:
            requestedMatches = false
        }
        guard requestedMatches else { return nil }
        guard rootScopeAvailability(rootScope) == .available else { return nil }

        let distinctRootIDs = expectedPathByID.keys.sorted { $0.uuidString < $1.uuidString }
        var tokens: [WorkspaceContextRootLifetimeToken] = []
        tokens.reserveCapacity(distinctRootIDs.count)
        var seenTokenIDs = Set<ObjectIdentifier>()
        for rootID in distinctRootIDs {
            guard let token = rootLifetimeTokensByID[rootID],
                  token.isCurrent,
                  seenTokenIDs.insert(ObjectIdentifier(token)).inserted
            else { return nil }
            tokens.append(token)
        }
        guard !tokens.isEmpty else { return nil }

        return WorkspaceSessionRootLifetimeSnapshot(
            tokens: tokens,
            physicalRootPaths: expectedPaths.sorted()
        )
    }

    package func primaryRootReadinessObservation(orderedPaths: [String]) -> WorkspacePrimaryRootReadinessObservation {
        let primaryRoots = rootStatesByID.values.filter {
            $0.root.kind == .primaryWorkspace && !isDetachedRetainedRoot($0.root.id)
        }.map {
            WorkspaceRootRef(id: $0.root.id, name: $0.root.name, fullPath: $0.root.fullPath)
        }
        var requested: [WorkspaceRootRef] = []
        var missing: [String] = []
        var wrongKind: [String] = []
        var nonqueryable: [String] = []
        for path in orderedPaths {
            guard let id = rootIDsByStandardizedPath[path], let root = rootStatesByID[id]?.root else {
                missing.append(path)
                continue
            }
            guard root.kind == .primaryWorkspace else {
                wrongKind.append(path)
                continue
            }
            let ref = WorkspaceRootRef(id: id, name: root.name, fullPath: root.fullPath)
            guard !isDetachedRetainedRoot(id),
                  case .valid = WorkspaceLookupRootSelectorValidator.validate(canonicalRoots: [ref], physicalRoots: [])
            else {
                missing.append(path)
                continue
            }
            requested.append(ref)
            if !publishedSeededAuthorityIsQueryable(rootID: id) { nonqueryable.append(path) }
        }
        return WorkspacePrimaryRootReadinessObservation(
            primaryRoots: primaryRoots, requestedRoots: requested, missingPaths: missing,
            wrongKindPaths: wrongKind, nonqueryablePaths: nonqueryable
        )
    }

    package func rootScopeAvailability(_ rootScope: WorkspaceLookupRootScope) -> WorkspaceLookupRootScopeAvailability {
        let missing: [String]
        switch rootScope {
        case .visibleWorkspace, .visibleWorkspacePlusGitData, .allLoaded, .allLoadedExcludingGitData:
            return .available
        case let .sessionBoundWorkspace(requestedCanonicalRootPaths, requestedPhysicalRootPaths):
            guard !requestedCanonicalRootPaths.isEmpty || !requestedPhysicalRootPaths.isEmpty else {
                return .sessionWorktreeUnavailable(missingPhysicalRootPaths: [])
            }
            let requested = Set(requestedPhysicalRootPaths.map {
                StandardizedPath.absolute(($0 as NSString).expandingTildeInPath)
            })
            missing = requested.filter { path in
                guard let rootID = rootIDsByStandardizedPath[path],
                      rootStatesByID[rootID]?.root.kind == .sessionWorktree,
                      publishedSeededAuthorityIsQueryable(rootID: rootID)
                else { return true }
                var isDirectory: ObjCBool = false
                return !FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) ||
                    !isDirectory.boolValue
            }.sorted()
        case let .validatedSessionBoundWorkspace(canonicalRoots, physicalRoots, _):
            guard !canonicalRoots.isEmpty || !physicalRoots.isEmpty else {
                return .sessionWorktreeUnavailable(missingPhysicalRootPaths: [])
            }
            guard case let .valid(selector) = WorkspaceLookupRootSelectorValidator.validate(
                canonicalRoots: canonicalRoots,
                physicalRoots: physicalRoots
            ) else {
                return .sessionWorktreeUnavailable(missingPhysicalRootPaths: [])
            }
            missing = (
                selector.canonicalRootPathsByID.map { ($0.key, $0.value, WorkspaceRootKind.primaryWorkspace) }
                    + selector.physicalRootPathsByID.map { ($0.key, $0.value, WorkspaceRootKind.sessionWorktree) }
            )
            .compactMap { rootID, expectedPath, expectedKind in
                guard let currentRoot = rootStatesByID[rootID]?.root,
                      currentRoot.kind == expectedKind,
                      currentRoot.standardizedFullPath == expectedPath,
                      publishedSeededAuthorityIsQueryable(rootID: rootID)
                else { return expectedPath }
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(
                    atPath: currentRoot.standardizedFullPath,
                    isDirectory: &isDirectory
                ) && isDirectory.boolValue ? nil : currentRoot.standardizedFullPath
            }.sorted()
        }
        return missing.isEmpty
            ? .available
            : .sessionWorktreeUnavailable(missingPhysicalRootPaths: missing)
    }
}
