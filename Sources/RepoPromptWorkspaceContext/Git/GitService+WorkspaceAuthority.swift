import Foundation
import RepoPromptSettingsCore
import RepoPromptVCS

/// Supplies resolved global ignore content for authority/prefix-control digests.
/// App composition installs `IgnoreRulesManager.shared.resolvedGlobalIgnoreContent()`;
/// headless module consumers default to canonical global ignore defaults.
package enum WorkspaceGlobalIgnoreDefaultsProvider {
    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var provider: @Sendable () async -> String = {
            IgnoreSettingsDefaults.canonicalGlobalIgnoreDefaults
        }

        func currentProvider() -> @Sendable () async -> String {
            lock.lock()
            let current = provider
            lock.unlock()
            return current
        }

        func install(_ provider: @escaping @Sendable () async -> String) {
            lock.lock()
            self.provider = provider
            lock.unlock()
        }
    }

    private static let storage = Storage()

    package static func install(_ provider: @escaping @Sendable () async -> String) {
        storage.install(provider)
    }

    package static func resolvedGlobalIgnoreContent() async -> String {
        await storage.currentProvider()()
    }
}

package struct GitWorkspaceAuthorityMutationObserver: GitMutationLifecycleObserver {
    package let authority: GitWorkspaceStateAuthority

    package init(authority: GitWorkspaceStateAuthority = .shared) {
        self.authority = authority
    }

    package func beginMutation(
        layout: GitRepositoryLayout,
        kind: GitRepositoryMutationKind,
        correlationID: UUID?
    ) async -> GitMutationLifecycleToken? {
        let token = await authority.beginMutation(
            repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: layout),
            kind: Self.workspaceMutationKind(for: kind),
            correlationID: correlationID
        )
        return GitMutationLifecycleToken(id: token.id, payload: token)
    }

    package func finishMutation(
        _ token: GitMutationLifecycleToken,
        outcome: GitRepositoryMutationOutcome
    ) async {
        guard let mutationToken = token.payload as? GitWorkspaceMutationToken else { return }
        await authority.finishMutation(
            mutationToken,
            outcome: Self.workspaceMutationOutcome(for: outcome)
        )
    }

    private static func workspaceMutationKind(
        for kind: GitRepositoryMutationKind
    ) -> GitWorkspaceMutationKind {
        switch kind {
        case .worktreeCreate: .worktreeCreate
        case .branchSwitch: .branchSwitch
        case .fetch: .fetch
        case .mergeApply: .mergeApply
        case .mergeCommit: .mergeCommit
        case .mergeContinue: .mergeContinue
        case .mergeAbort: .mergeAbort
        }
    }

    private static func workspaceMutationOutcome(
        for outcome: GitRepositoryMutationOutcome
    ) -> GitWorkspaceMutationOutcome {
        switch outcome {
        case .succeeded: .succeeded
        case .failed: .failed
        case .cancelled: .cancelled
        }
    }
}

extension GitService: WorkspaceGitClient {}

package extension GitService {
    var workspaceStateAuthority: GitWorkspaceStateAuthority {
        (mutationLifecycleObserver as? GitWorkspaceAuthorityMutationObserver)?.authority ?? .shared
    }

    init(
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        processAdmissionController: GitProcessAdmissionController = .shared,
        workspaceStateAuthority: GitWorkspaceStateAuthority,
        processTerminationGrace: Duration = GitService.gitProcessTerminationGrace,
        processSpawner: @escaping ProcessSpawner = GitService.defaultProcessSpawner,
        worktreeLayoutCacheLimit: Int = 128,
        untrackedStatsCacheLimit: Int = 4096,
        inheritedProcessEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.init(
            gitExecutableURL: gitExecutableURL,
            processAdmissionController: processAdmissionController,
            mutationLifecycleObserver: GitWorkspaceAuthorityMutationObserver(authority: workspaceStateAuthority),
            processTerminationGrace: processTerminationGrace,
            processSpawner: processSpawner,
            worktreeLayoutCacheLimit: worktreeLayoutCacheLimit,
            untrackedStatsCacheLimit: untrackedStatsCacheLimit,
            inheritedProcessEnvironment: inheritedProcessEnvironment
        )
    }

    func generationFencedAuthoritySnapshot(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix
    ) async throws -> GitWorkspaceAuthoritySnapshot {
        let fence = try await pendingInitializationAuthorityFence(
            layout: layout,
            prefix: prefix
        )
        await workspaceStateAuthority.retireEphemeralAuthorityLease(
            fence.lease,
            observationToken: fence.metadataObservationToken
        )
        return fence.snapshot
    }

    /// Captures exact target authority while retaining every metadata path
    /// (including dynamically resolved external policy files) needed to prove
    /// the lease current through hidden root preparation and publication.
    func pendingInitializationAuthorityFence(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix
    ) async throws -> GitWorkspacePendingInitializationAuthorityFence {
        try await capturePendingInitializationAuthorityFence(
            layout: layout,
            prefix: prefix,
            revalidationUsed: false
        )
    }

    /// Returns without issuing Git commands while the retained lease is
    /// current. Once invalidated, all already accepted signals coalesce into
    /// one generation-fenced recapture. A changed snapshot, an event during
    /// recapture, or any later invalidation fails closed and releases the
    /// consumed fence. No timer or polling path exists.
    func validateOrRevalidatePendingInitializationAuthorityFence(
        _ fence: GitWorkspacePendingInitializationAuthorityFence
    ) async throws -> GitWorkspacePendingInitializationAuthorityFence {
        switch await workspaceStateAuthority.pendingInitializationFenceDecision(fence) {
        case .current:
            return fence
        case .fallback:
            await workspaceStateAuthority.releasePendingInitializationAuthorityFence(fence)
            throw GitWorkspaceAuthorityUnavailableReason.superseded
        case let .revalidationRequired(latestAcceptedMetadataWatermark):
            do {
                let replacement = try await capturePendingInitializationAuthorityFence(
                    layout: fence.targetLayout,
                    prefix: fence.repositoryRelativeRootPrefix,
                    revalidationUsed: true
                )
                guard replacement.snapshot == fence.snapshot,
                      replacement.acceptedMetadataWatermark >= latestAcceptedMetadataWatermark,
                      await workspaceStateAuthority.pendingInitializationAuthorityFenceIsCurrent(replacement)
                else {
                    await workspaceStateAuthority.releasePendingInitializationAuthorityFence(replacement)
                    throw GitWorkspaceAuthorityUnavailableReason.superseded
                }
                await workspaceStateAuthority.releasePendingInitializationAuthorityFence(fence)
                return replacement
            } catch {
                await workspaceStateAuthority.releasePendingInitializationAuthorityFence(fence)
                throw error
            }
        }
    }

    func releasePendingInitializationAuthorityFence(
        _ fence: GitWorkspacePendingInitializationAuthorityFence
    ) async {
        await workspaceStateAuthority.releasePendingInitializationAuthorityFence(fence)
    }

    /// Captures fresh published-root authority after an event-driven
    /// invalidation. Unlike pending bootstrap's one-shot revalidation budget,
    /// each completed published mutation receives a new exact fence; callers
    /// decide whether an unchanged snapshot permits targeted reuse or requires
    /// one authoritative filesystem reconciliation.
    func recapturePublishedInitializationAuthorityFence(
        replacing fence: GitWorkspacePendingInitializationAuthorityFence
    ) async throws -> GitWorkspacePendingInitializationAuthorityFence {
        try await capturePendingInitializationAuthorityFence(
            layout: fence.targetLayout,
            prefix: fence.repositoryRelativeRootPrefix,
            revalidationUsed: false
        )
    }

    func capturePendingInitializationAuthorityFence(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        revalidationUsed: Bool
    ) async throws -> GitWorkspacePendingInitializationAuthorityFence {
        let scope = GitWorkspaceAuthorityScopeKey(
            repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: layout),
            repositoryRelativeRootPrefix: prefix
        )
        // Refuse before the first Git command. This catches a newly materialized
        // linked-worktree key through the common-directory mutation fence.
        if let reason = await workspaceStateAuthority.collectionMutationFenceReason(
            for: scope.repositoryKey
        ) {
            throw reason
        }

        var discoveryObservation: GitWorkspaceMetadataMonitor.RetainToken?
        var replacementObservation: GitWorkspaceMetadataMonitor.RetainToken?
        do {
            let discoveryToken = try await workspaceStateAuthority.retainMetadataObservation(for: layout)
            discoveryObservation = discoveryToken
            let discovery = try await workspaceAuthoritySnapshot(in: layout, prefix: prefix)
            let discoveredExternalPaths = Self.canonicalPathSet(
                discovery.metadata.resolvedExternalAuthorityPaths
            )
            let observation = try await workspaceStateAuthority.retainMetadataObservation(
                for: layout,
                additionalAuthorityPaths: discovery.metadata.resolvedExternalAuthorityPaths
            )
            replacementObservation = observation
            await workspaceStateAuthority.releaseMetadataObservation(discoveryToken)
            discoveryObservation = nil

            let scope = GitWorkspaceAuthorityScopeKey(
                repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: layout),
                repositoryRelativeRootPrefix: prefix
            )
            let captureToken: GitWorkspaceAuthorityCaptureToken
            switch await workspaceStateAuthority.beginCollection(scopeKey: scope) {
            case let .success(value): captureToken = value
            case let .failure(reason): throw reason
            }
            let captured = try await workspaceAuthoritySnapshot(in: layout, prefix: prefix)
            guard Self.canonicalPathSet(captured.metadata.resolvedExternalAuthorityPaths) == discoveredExternalPaths,
                  await workspaceStateAuthority.metadataObservationIsCurrent(
                      observation,
                      for: layout,
                      additionalAuthorityPaths: captured.metadata.resolvedExternalAuthorityPaths,
                      expectedAcceptedWatermark: captureToken.acceptedMetadataWatermark
                  )
            else { throw GitWorkspaceAuthorityUnavailableReason.invalidatedDuringCollection }
            let lease: GitWorkspaceAuthorityLease
            switch await workspaceStateAuthority.install(captured.snapshot, capturedUsing: captureToken) {
            case let .success(value): lease = value
            case let .failure(reason): throw reason
            }
            guard await workspaceStateAuthority.isCurrent(lease) else {
                throw GitWorkspaceAuthorityUnavailableReason.invalidatedDuringCollection
            }
            replacementObservation = nil
            return GitWorkspacePendingInitializationAuthorityFence(
                snapshot: lease.snapshot,
                lease: lease,
                metadataObservationToken: observation,
                acceptedMetadataWatermark: lease.acceptedMetadataWatermark,
                targetLayout: layout,
                repositoryRelativeRootPrefix: prefix,
                additionalAuthorityPaths: captured.metadata.resolvedExternalAuthorityPaths,
                revalidationUsed: revalidationUsed
            )
        } catch {
            if let discoveryObservation {
                await workspaceStateAuthority.releaseMetadataObservation(discoveryObservation)
            }
            if let replacementObservation {
                await workspaceStateAuthority.releaseMetadataObservation(replacementObservation)
            }
            throw error
        }
    }

    func currentAuthorityLease(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix
    ) async throws -> GitWorkspaceAuthorityLease {
        switch await workspaceStateAuthority.currentLease(
            for: GitWorkspaceAuthorityRepositoryKey(layout: layout),
            prefix: prefix
        ) {
        case let .success(lease): return lease
        case let .failure(reason): throw reason
        }
    }
}
