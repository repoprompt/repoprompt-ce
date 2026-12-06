import Foundation
import RepoPromptCodeMapCore
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptPersistence
import RepoPromptVCS
@testable import RepoPromptWorkspaceContext

enum IsolatedCodemapTestGitError: Error {
    case unexpectedGitOperation(String)
}

/// Minimal non-Git `WorkspaceGitClient` stub for pure filesystem-root tests in
/// `RepoPromptWorkspaceContextTests` without depending on `RepoPromptApp` or Git subprocesses.
struct NonGitTestWorkspaceGitClient: WorkspaceGitClient {
    func isGitProcessError(_: Error) -> Bool {
        false
    }

    func retainRepositoryLayout(_: GitRepositoryLayout) async {}
    func releaseRepositoryLayout(workTreeRoot _: URL, expectedGitDirectory _: URL) async {}
    func findGitRoot(from _: URL) async throws -> URL? {
        nil
    }

    func gitRepositoryKind(at _: URL) async throws -> GitRepositoryKind {
        .nonGit
    }

    func generationFencedAuthoritySnapshot(
        layout _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix
    ) async throws -> GitWorkspaceAuthoritySnapshot {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func pendingInitializationAuthorityFence(
        layout _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix
    ) async throws -> GitWorkspacePendingInitializationAuthorityFence {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func releasePendingInitializationAuthorityFence(_: GitWorkspacePendingInitializationAuthorityFence) async {}

    func recapturePublishedInitializationAuthorityFence(
        replacing _: GitWorkspacePendingInitializationAuthorityFence
    ) async throws -> GitWorkspacePendingInitializationAuthorityFence {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func resolveGitBlobRepository(containing _: URL) async throws -> GitRepositoryLayout? {
        nil
    }

    func spoolLoadedRootTreeInventory(
        _: GitObjectID,
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        resourcePolicy _: GitRawOutputSpoolResourcePolicy,
        priority _: GitProcessAdmissionPriority
    ) async throws -> GitLoadedRootTreeInventorySpool {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func diffTrees(
        baseTreeOID _: GitObjectID,
        targetTreeOID _: GitObjectID,
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        limits _: GitWorktreeInitializationLimits,
        priority _: GitProcessAdmissionPriority
    ) async throws -> [GitTreeDeltaRecord] {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func writeTreeDeltaEvidence(
        baseTreeOID _: GitObjectID,
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        authorityFence _: GitWorkspacePendingInitializationAuthorityFence,
        attemptID _: UUID,
        suppliedCreationCutProvenanceBytes _: Data?,
        store _: GitTargetEvidenceManifestStore,
        evidenceResourcePolicy _: GitTargetEvidenceResourcePolicy,
        spoolResourcePolicy _: GitRawOutputSpoolResourcePolicy,
        pathPolicy _: GitTargetEvidencePathPolicy,
        priority _: GitProcessAdmissionPriority
    ) async throws -> GitTargetTreeDeltaEvidenceLease {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func writeIndexEvidence(
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        authorityFence _: GitWorkspacePendingInitializationAuthorityFence,
        attemptID _: UUID,
        suppliedCreationCutProvenanceBytes _: Data?,
        store _: GitTargetEvidenceManifestStore,
        evidenceResourcePolicy _: GitTargetEvidenceResourcePolicy,
        spoolResourcePolicy _: GitRawOutputSpoolResourcePolicy,
        pathPolicy _: GitTargetEvidencePathPolicy,
        priority _: GitProcessAdmissionPriority
    ) async throws -> GitTargetIndexEvidenceLease {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func writeStatusEvidence(
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        authorityFence _: GitWorkspacePendingInitializationAuthorityFence,
        attemptID _: UUID,
        suppliedCreationCutProvenanceBytes _: Data?,
        store _: GitTargetEvidenceManifestStore,
        includeUntracked _: Bool,
        includeIgnored _: Bool,
        evidenceResourcePolicy _: GitTargetEvidenceResourcePolicy,
        spoolResourcePolicy _: GitRawOutputSpoolResourcePolicy,
        pathPolicy _: GitTargetEvidencePathPolicy,
        priority _: GitProcessAdmissionPriority
    ) async throws -> GitTargetStatusEvidenceLease {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func workspaceAuthoritySnapshot(
        in _: GitRepositoryLayout,
        prefix _: GitRepositoryRelativeRootPrefix,
        priority _: GitProcessAdmissionPriority,
        cacheMode _: GitPrefixControlEvidenceCacheMode
    ) async throws -> (metadata: GitWorkspaceAuthorityMetadata, snapshot: GitWorkspaceAuthoritySnapshot) {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func gitBlobObjectFormat(at _: URL) async throws -> GitObjectFormat {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func gitBlobObjectSize(in _: GitRepositoryLayout, oid _: GitBlobOID) async throws -> UInt64 {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func gitBlobObjectBytes(in _: GitRepositoryLayout, oid _: GitBlobOID, expectedByteCount _: Int) async throws -> Data {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func gitBlobIndexEntries(at _: URL, repositoryRelativePaths _: [String]) async throws -> [GitBlobIndexEntry] {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func gitBlobStatusRecords(at _: URL, repositoryRelativePaths _: [String]) async throws -> [GitPorcelainV2PathRecord] {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func gitBlobAttributes(at _: URL, repositoryRelativePaths _: [String]) async throws -> [String: GitBlobPathAttributes] {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func gitBlobCheckoutConfiguration(at _: URL) async throws -> GitBlobCheckoutConfiguration {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }

    func gitCodemapAuthorityConfiguration(at _: URL) async throws -> GitCodemapAuthorityConfiguration {
        throw IsolatedCodemapTestGitError.unexpectedGitOperation(#function)
    }
}

struct IsolatedCodemapTestEnvironment {
    let store: WorkspaceFileContextStore
    let runtime: CodeMapArtifactRuntime
    let runtimeRootURL: URL

    static func make(
        runtimeRootURL: URL,
        builder: CodeMapArtifactBuilderClient = CodeMapArtifactBuilderClient(),
        coordinatorPolicy: CodeMapArtifactBuildCoordinatorPolicy = .default,
        coordinatorHooks: CodeMapArtifactBuildCoordinatorHooks = .none,
        bindingEnginePolicy: WorkspaceCodemapBindingEnginePolicy = .default,
        graphIndexBuildLaunchPolicy: WorkspaceFileContextStore.CodemapGraphIndexBuildLaunchPolicyForTesting = .disabled,
        catalogActor: WorkspaceCatalogActor = WorkspaceCatalogActor(),
        tokenAccountingActor: TokenAccountingActor = TokenAccountingActor()
    ) throws -> Self {
        let gitClient = NonGitTestWorkspaceGitClient()
        let ignoreRulesManager = IgnoreRulesManager(
            globalIgnoreProvider: { "" },
            ignorePolicyResolver: { _ in .nonGitRoot },
            repositoryRootValidator: { _ in false }
        )
        let authority = GitWorkspaceStateAuthority()
        let flightCoordinator = WorkspaceRootTargetEvidenceCoordinator()
        let host = WorkspaceFileContextHost(
            rootReusableSnapshotCoordinator: WorkspaceRootReusableSnapshotCoordinator(
                gitService: gitClient,
                authority: authority
            ),
            rootMaterializationHintEvaluator: WorkspaceRootMaterializationHintEvaluator(
                gitService: gitClient,
                authority: authority
            ),
            rootSeedPlanner: WorkspaceRootSeedPlanner(
                gitService: gitClient,
                authority: authority,
                flightCoordinator: flightCoordinator
            ),
            workspaceStateAuthority: authority,
            worktreeSeedGitService: gitClient,
            fileSystemFactory: WorkspaceFileSystemServiceFactory { path, repo, cursor, symlinks, hierarchical in
                try await FileSystemService(
                    path: path,
                    respectRepoIgnore: repo,
                    respectCursorignore: cursor,
                    skipSymlinks: symlinks,
                    enableHierarchicalIgnores: hierarchical,
                    ignoreRulesManager: ignoreRulesManager
                )
            }
        )

        let registry = WorkspaceCodemapBindingIntegrationRegistry()
        let namespaceSalt = Data(repeating: 0x5A, count: GitBlobRepositoryNamespace.saltByteCount)
        let runtime = try CodeMapArtifactRuntime(
            rootURL: runtimeRootURL,
            builder: builder,
            coordinatorPolicy: coordinatorPolicy,
            coordinatorHooks: coordinatorHooks,
            bindingIntegrationRegistry: registry,
            bindingEngineFactory: { runtime in
                WorkspaceCodemapBindingEngine(
                    runtime: runtime,
                    services: WorkspaceCodemapBindingEngineServices(
                        capability: WorkspaceCodemapRootCapabilityService(
                            gitService: gitClient,
                            namespaceSalt: namespaceSalt
                        ),
                        identity: GitBlobIdentityService(gitService: gitClient),
                        materialization: GitBlobSourceMaterializationService(gitService: gitClient)
                    ),
                    sourceReader: registry.makeValidatedSourceReaderClient(),
                    catalogClient: registry.makeBindingCatalogClient(),
                    policy: bindingEnginePolicy
                )
            }
        )

        let store = WorkspaceFileContextStore(
            host: host,
            codemapRuntimeProvider: { runtime },
            codemapGitEligibilityProbe: .production(gitService: gitClient),
            nonGitCodeMapsEnabled: true,
            codemapGraphIndexBuildLaunchPolicyForTesting: graphIndexBuildLaunchPolicy,
            catalogActor: catalogActor,
            tokenAccountingActor: tokenAccountingActor
        )
        return Self(store: store, runtime: runtime, runtimeRootURL: runtimeRootURL)
    }
}
