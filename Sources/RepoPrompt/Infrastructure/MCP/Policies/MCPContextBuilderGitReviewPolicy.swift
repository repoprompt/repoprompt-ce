import Foundation
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

enum MCPContextBuilderGitReviewOperation: String {
    case status, diff, log, show, blame
}

struct MCPContextBuilderGitPublicationFence {
    let target: ContextBuilderReviewTarget
}

struct MCPContextBuilderGitReviewAdmission {
    let target: ContextBuilderReviewTarget?
    let implicitRepositories: [GitRepoDescriptor]?
    let preferredDefaultRepository: GitRepoDescriptor?
    let publicationFence: MCPContextBuilderGitPublicationFence?
}

extension MCPContextBuilderGitReviewAdmission {
    /// Default for an omitted or relative selector under an available frozen Context Builder target: its
    /// primary checkout, never the ambient workspace election. A target whose primary checkout is no longer
    /// discovered is a discovery refusal. Nil when no frozen target governs the request (no Context Builder
    /// run, or a deferred/unavailable target admitting explicit read-only inspection), leaving the election.
    func frozenDefaultRepository() throws -> GitRepoDescriptor? {
        guard target != nil else { return nil }
        guard let preferredDefaultRepository else {
            throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(.checkoutIdentityChanged)
        }
        return preferredDefaultRepository
    }
}

struct MCPContextBuilderGitPublishedOutcome {
    let repository: GitRepoDescriptor
    let manifest: GitDiffSnapshotManifest?
    let hasPublishedArtifacts: Bool
}

enum MCPContextBuilderGitReviewPolicyError: Equatable, LocalizedError {
    case targetDeferred
    case targetUnavailable(ContextBuilderReviewTargetUnavailableReason)
    case publicationOutsideFrozenTarget
    case implicitMultiRepositoryOperation
    case publishedRepositoryMismatch
    case incompletePublishedMetadata
    case publishedOutcomeMismatch
    case publishedCheckoutMismatch

    var errorDescription: String? {
        switch self {
        case .targetDeferred:
            // Discovery agents are told to publish review artifacts, so this refusal must name the
            // read-only path that remains admitted while the review target is still unelected.
            """
            Context Builder review target election is deferred until discovery completes and freezes its review target. \
            Inspect Git read-only instead: pass repo_root or repo_key and omit artifacts \
            (e.g. {"op":"diff","repo_root":"<root>","detail":"full"}). Diff artifacts cannot be published or selected \
            for this run; select the changed source files with manage_selection.
            """
        case let .targetUnavailable(reason):
            reason.localizedDescription
        case .publicationOutsideFrozenTarget:
            "Context Builder Git artifacts may only be published for the frozen selected repository target."
        case .implicitMultiRepositoryOperation:
            "The frozen Context Builder selection owns multiple repositories; specify repo_root or repo_key for this operation."
        case .publishedRepositoryMismatch:
            "Published Git artifact repository did not match the frozen Context Builder target."
        case .incompletePublishedMetadata:
            "Published Git artifact metadata was incomplete for the frozen Context Builder target."
        case .publishedOutcomeMismatch:
            "Published Git artifact outcomes did not match the frozen Context Builder target."
        case .publishedCheckoutMismatch:
            "Published Git artifact checkout did not match its requested frozen Context Builder target."
        }
    }
}

struct MCPContextBuilderGitReviewPolicy {
    func admit(
        resolution: ContextBuilderReviewTargetResolution?,
        hasExplicitSelector: Bool,
        requestsArtifactPublication: Bool,
        operation: MCPContextBuilderGitReviewOperation,
        allRepositories: [GitRepoDescriptor],
        store: WorkspaceFileContextStore
    ) async throws -> MCPContextBuilderGitReviewAdmission {
        guard let resolution else {
            return MCPContextBuilderGitReviewAdmission(
                target: nil,
                implicitRepositories: nil,
                preferredDefaultRepository: nil,
                publicationFence: nil
            )
        }

        if resolution.restrictsGitToExplicitReadOnly {
            guard hasExplicitSelector, !requestsArtifactPublication else {
                if case let .unavailable(reason) = resolution {
                    throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(reason)
                }
                throw MCPContextBuilderGitReviewPolicyError.targetDeferred
            }
            return MCPContextBuilderGitReviewAdmission(
                target: nil,
                implicitRepositories: nil,
                preferredDefaultRepository: nil,
                publicationFence: nil
            )
        }
        guard let target = resolution.availableTarget else {
            throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(.missingFrozenTarget)
        }
        if let reason = await ContextBuilderReviewTargetResolver().revalidate(target, store: store) {
            throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(reason)
        }

        let preferredDefaultRepository = allRepositories.first(where: target.primaryCheckout.matches)
        let implicitRepositories: [GitRepoDescriptor]?
        if hasExplicitSelector {
            implicitRepositories = nil
        } else {
            guard let repositories = target.repositories(from: allRepositories), !repositories.isEmpty else {
                throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(.checkoutIdentityChanged)
            }
            if repositories.count > 1, operation != .status, operation != .diff {
                throw MCPContextBuilderGitReviewPolicyError.implicitMultiRepositoryOperation
            }
            implicitRepositories = repositories
        }

        return MCPContextBuilderGitReviewAdmission(
            target: target,
            implicitRepositories: implicitRepositories,
            preferredDefaultRepository: preferredDefaultRepository,
            publicationFence: requestsArtifactPublication
                ? MCPContextBuilderGitPublicationFence(target: target)
                : nil
        )
    }

    func validatePublicationRepositories(
        _ repositories: [GitRepoDescriptor],
        fence: MCPContextBuilderGitPublicationFence
    ) throws {
        guard repositories.allSatisfy(fence.target.contains) else {
            throw MCPContextBuilderGitReviewPolicyError.publicationOutsideFrozenTarget
        }
    }

    enum PublishedArtifactRoot {
        case loaded(WorkspaceRootRef)
        case unavailable(String)
    }

    /// The root is needed for selection, but even a warning-only reply can expose
    /// the published diff. Validate the frozen checkout after either load outcome.
    func resolvePublishedArtifactRoot(
        using load: @MainActor @Sendable () async throws -> WorkspaceRootRef,
        outcomes: [MCPContextBuilderGitPublishedOutcome],
        publishedArtifactSetCount: Int,
        fence: MCPContextBuilderGitPublicationFence?,
        store: WorkspaceFileContextStore
    ) async throws -> PublishedArtifactRoot {
        try Task.checkCancellation()
        let result: PublishedArtifactRoot
        do {
            result = try await .loaded(load())
        } catch let error as CancellationError {
            throw error
        } catch {
            result = .unavailable(error.localizedDescription)
        }

        try Task.checkCancellation()
        if let fence {
            try await validatePublishedOutcomes(
                outcomes,
                publishedArtifactSetCount: publishedArtifactSetCount,
                fence: fence,
                store: store
            )
        }
        try Task.checkCancellation()
        return result
    }

    private func validatePublishedOutcomes(
        _ outcomes: [MCPContextBuilderGitPublishedOutcome],
        publishedArtifactSetCount: Int,
        fence: MCPContextBuilderGitPublicationFence,
        store: WorkspaceFileContextStore
    ) async throws {
        var matchedTargets: [ContextBuilderReviewCheckoutTarget] = []
        for outcome in outcomes {
            switch (outcome.manifest, outcome.hasPublishedArtifacts) {
            case (nil, false):
                continue
            case let (.some(manifest), true):
                guard let target = fence.target.checkout(matching: outcome.repository) else {
                    throw MCPContextBuilderGitReviewPolicyError.publishedRepositoryMismatch
                }
                guard target.matches(manifest) else {
                    throw MCPContextBuilderGitReviewPolicyError.publishedCheckoutMismatch
                }
                matchedTargets.append(target)
            case (nil, true), (.some, false):
                throw MCPContextBuilderGitReviewPolicyError.incompletePublishedMetadata
            }
        }

        guard matchedTargets.count == publishedArtifactSetCount else {
            throw MCPContextBuilderGitReviewPolicyError.publishedOutcomeMismatch
        }
        guard Set(matchedTargets.map(\.identityKey)).count == matchedTargets.count else {
            throw MCPContextBuilderGitReviewPolicyError.publishedCheckoutMismatch
        }
        if let reason = await ContextBuilderReviewTargetResolver().revalidate(fence.target, store: store) {
            throw MCPContextBuilderGitReviewPolicyError.targetUnavailable(reason)
        }
    }
}
