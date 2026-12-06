import CryptoKit
import Darwin
import Foundation
import OSLog
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptProcess
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension GitService {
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

    func copyWorktreeIncludeFilesIfRequested(
        request: GitWorktreeCreateRequest,
        sourceRepoURL: URL,
        destinationURL: URL
    ) async throws -> GitWorktreeIncludeCopyResult? {
        guard request.copyWorktreeIncludeFiles,
              let appManagedContainer = request.appManagedContainer,
              Self.isPath(destinationURL, equalToOrInside: appManagedContainer)
        else { return nil }
        let includeURL = sourceRepoURL.appendingPathComponent(".worktreeinclude", isDirectory: false)
        guard FileManager.default.fileExists(atPath: includeURL.path) else { return nil }
        let physicalMutationGuard = try await MCPDomainMutationCommitContext.physicalMutationGuard()
        if MCPDomainMutationCommitContext.controller != nil, physicalMutationGuard == nil {
            return GitWorktreeIncludeCopyResult(
                copiedCount: 0,
                matchedCount: 0,
                errorSummaries: ["protected .worktreeinclude copying has no admitted path fence"]
            )
        }

        do {
            let (stdout, stderr, exitCode) = try await runGit(
                ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"],
                at: sourceRepoURL
            )
            guard exitCode == 0 else {
                return GitWorktreeIncludeCopyResult(
                    copiedCount: 0,
                    matchedCount: 0,
                    errorSummaries: ["could not list Git-ignored files: \(stderr)"]
                )
            }
            var untrackedStdout = ""
            if request.copyWorktreeIncludeUntrackedFiles {
                let (untracked, untrackedStderr, untrackedExitCode) = try await runGit(
                    ["ls-files", "--others", "--exclude-standard", "-z"],
                    at: sourceRepoURL
                )
                guard untrackedExitCode == 0 else {
                    return GitWorktreeIncludeCopyResult(
                        copiedCount: 0,
                        matchedCount: 0,
                        errorSummaries: ["could not list untracked files: \(untrackedStderr)"]
                    )
                }
                untrackedStdout = untracked
            }
            return try GitWorktreeIncludeCopier.copyIncludedFiles(
                from: sourceRepoURL,
                to: destinationURL,
                ignoredFilesNULOutput: stdout,
                untrackedFilesNULOutput: untrackedStdout,
                appManagedContainer: appManagedContainer,
                physicalMutationGuard: physicalMutationGuard
            )
        } catch let error as DomainMutationPathFenceError {
            throw error
        } catch {
            return GitWorktreeIncludeCopyResult(
                copiedCount: 0,
                matchedCount: 0,
                errorSummaries: ["could not copy .worktreeinclude files: \(error.localizedDescription)"]
            )
        }
    }

    // MARK: - Tracked checkout APFS clone fast path

    struct TrackedCheckoutClonePlan {
        let sourceRoot: URL
        let commonDirectory: URL
        let treeOID: String
        let entries: [GitWorktreeTrackedTreeEntry]
        /// Paths whose raw bytes must equal their blob (see `assessCheckoutAttributes`).
        let rawByteVerificationPaths: [String]
        let rawByteVerificationObjectIDs: [String]
        let physicalMutationGuard: GitWorktreePhysicalMutationGuardBox
    }

    enum TrackedCheckoutCloneDecision {
        case eligible(TrackedCheckoutClonePlan)
        case ineligible(GitWorktreeTrackedCloneIneligibility)
    }

    /// Decides, before `git worktree add`, whether tracked files can be APFS clones of the
    /// source checkout. Every check is read-only and conservative: anything that could make a
    /// fresh checkout differ from the clean source bytes leaves the work to an ordinary Git
    /// checkout. Git failures while probing also choose the ordinary path.
    func trackedCheckoutCloneDecision(
        request: GitWorktreeCreateRequest,
        sourceLayout: GitRepositoryLayout?
    ) async throws -> TrackedCheckoutCloneDecision {
        guard request.cloneTrackedCheckout else { return .ineligible(.notRequested) }
        guard !request.force else { return .ineligible(.forceRequested) }
        guard !request.allowExternalPath,
              let appManagedContainer = request.appManagedContainer,
              Self.isPath(request.path, equalToOrInside: appManagedContainer)
        else { return .ineligible(.destinationNotAppManaged) }
        guard let sourceLayout else { return .ineligible(.sourceLayoutUnavailable) }

        let physicalMutationGuard = try await MCPDomainMutationCommitContext.physicalMutationGuard()
        if MCPDomainMutationCommitContext.controller != nil, physicalMutationGuard == nil {
            return .ineligible(.protectedMutationWithoutCapability)
        }
        try physicalMutationGuard?.revalidate()

        do {
            return try await evaluateTrackedCheckoutClone(
                request: request,
                sourceLayout: sourceLayout,
                physicalMutationGuard: GitWorktreePhysicalMutationGuardBox(value: physicalMutationGuard)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DomainMutationPathFenceError {
            throw error
        } catch {
            return .ineligible(.gitCommandFailed)
        }
    }

    func evaluateTrackedCheckoutClone(
        request: GitWorktreeCreateRequest,
        sourceLayout: GitRepositoryLayout,
        physicalMutationGuard: GitWorktreePhysicalMutationGuardBox
    ) async throws -> TrackedCheckoutCloneDecision {
        let sourceRoot = sourceLayout.workTreeRoot.standardizedFileURL
        let volume: GitWorktreeTrackedCheckoutClone.VolumeProbe
        switch GitWorktreeTrackedCheckoutClone.probeVolumes(sourceRoot: sourceRoot, destination: request.path) {
        case let .success(probe): volume = probe
        case let .failure(reason): return .ineligible(reason)
        }

        let environment = GitWorktreeTrackedCheckoutClone.gitEnvironment
        func git(_ args: [String], stdin: Data? = nil) async throws -> (String, String, Int32) {
            try await runGit(args, at: sourceRoot, env: environment, stdin: stdin)
        }
        func trimmed(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let (config, _, configExitCode) = try await git(["config", "--list", "-z"])
        guard configExitCode == 0 else { return .ineligible(.gitCommandFailed) }
        let configAssessment = GitWorktreeTrackedCheckoutClone.assessConfig(config)
        if let reason = configAssessment.ineligibility { return .ineligible(reason) }

        let (sourceTree, _, sourceTreeExitCode) = try await git(["rev-parse", "--verify", "--quiet", "HEAD^{tree}"])
        let sourceTreeOID = trimmed(sourceTree)
        guard sourceTreeExitCode == 0, !sourceTreeOID.isEmpty else { return .ineligible(.sourceHeadUnavailable) }
        let targetRef = request.baseRef.flatMap { $0.isEmpty ? nil : $0 } ?? "HEAD"
        let (targetTree, _, targetTreeExitCode) = try await git(
            ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(targetRef)^{tree}"]
        )
        guard targetTreeExitCode == 0 else { return .ineligible(.baseTreeUnavailable) }
        guard trimmed(targetTree) == sourceTreeOID else { return .ineligible(.baseTreeMismatch) }

        // `worktree add --no-checkout` does not run `post-checkout`, so any hook (file-based or
        // configured) keeps the ordinary checkout that runs it.
        let (_, _, hookListExitCode) = try await git(["hook", "list", "post-checkout"])
        if hookListExitCode == 0 { return .ineligible(.postCheckoutHook) }
        let (hookPath, _, hookPathExitCode) = try await git(["rev-parse", "--git-path", "hooks/post-checkout"])
        guard hookPathExitCode == 0 else { return .ineligible(.gitCommandFailed) }
        let hookPathValue = trimmed(hookPath)
        let hookURL = hookPathValue.hasPrefix("/")
            ? URL(fileURLWithPath: hookPathValue)
            : sourceRoot.appendingPathComponent(hookPathValue)
        if FileManager.default.fileExists(atPath: hookURL.path) { return .ineligible(.postCheckoutHook) }

        let (status, _, statusExitCode) = try await git(
            ["status", "--porcelain=v2", "-z", "--untracked-files=no", "--ignore-submodules=none"]
        )
        guard statusExitCode == 0 else { return .ineligible(.gitCommandFailed) }
        guard status.isEmpty else { return .ineligible(.sourceHasTrackedChanges) }

        let (indexTags, _, indexTagsExitCode) = try await git(["ls-files", "-v", "-z"])
        guard indexTagsExitCode == 0 else { return .ineligible(.gitCommandFailed) }
        if GitWorktreeTrackedCheckoutClone.hasHiddenIndexState(indexTags) { return .ineligible(.hiddenIndexState) }

        // No `-l`: sizes would force Git to read every blob header.
        let (treeListing, _, treeListingExitCode) = try await git(
            ["ls-tree", "-r", "-z", "--full-tree", sourceTreeOID]
        )
        guard treeListingExitCode == 0 else { return .ineligible(.gitCommandFailed) }
        let entries: [GitWorktreeTrackedTreeEntry]
        switch GitWorktreeTrackedCheckoutClone.parseTree(treeListing, caseSensitiveVolume: volume.caseSensitive) {
        case let .success(parsed): entries = parsed
        case let .failure(reason): return .ineligible(reason)
        }

        let fileManager = FileManager.default
        let xdgConfigHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".config").path
        let attributeSourcesPresent = entries.contains { $0.pathComponents.last == ".gitattributes" }
            || configAssessment.attributesFileConfigured
            || fileManager.fileExists(atPath: sourceLayout.commonDir.appendingPathComponent("info/attributes").path)
            || fileManager.fileExists(atPath: sourceLayout.gitDir.appendingPathComponent("info/attributes").path)
            || fileManager.fileExists(atPath: URL(fileURLWithPath: xdgConfigHome).appendingPathComponent("git/attributes").path)
        var rawByteVerificationPaths: [String] = []
        var rawByteVerificationObjectIDs: [String] = []
        if attributeSourcesPresent {
            let paths = entries.map(\.relativePath).joined(separator: "\0") + "\0"
            let (attributes, _, attributesExitCode) = try await git(
                ["check-attr", "-z", "--stdin"] + GitWorktreeTrackedCheckoutClone.checkedAttributes,
                stdin: Data(paths.utf8)
            )
            guard attributesExitCode == 0 else { return .ineligible(.gitCommandFailed) }
            let assessment = GitWorktreeTrackedCheckoutClone.assessCheckoutAttributes(attributes)
            if assessment.blocksClone { return .ineligible(.checkoutAttributes) }
            let entriesByPath = Dictionary(
                entries.map { ($0.relativePath, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            for path in assessment.rawByteVerificationPaths {
                // `--stdin-paths` is line based; symlinks carry no line-ending conversion.
                guard !path.contains("\n") else { return .ineligible(.checkoutAttributes) }
                guard let entry = entriesByPath[path], entry.kind != .symbolicLink else { continue }
                rawByteVerificationPaths.append(path)
                rawByteVerificationObjectIDs.append(entry.objectID)
            }
            // A clean source can still hold CRLF bytes that normalize to an LF blob; an
            // ordinary checkout would write the blob bytes, so require raw equality up front.
            if !rawByteVerificationPaths.isEmpty {
                let (hashes, _, hashesExitCode) = try await git(
                    ["hash-object", "--no-filters", "--stdin-paths"],
                    stdin: Data((rawByteVerificationPaths.joined(separator: "\n") + "\n").utf8)
                )
                guard hashesExitCode == 0 else { return .ineligible(.gitCommandFailed) }
                guard hashes.split(separator: "\n").map(String.init) == rawByteVerificationObjectIDs else {
                    return .ineligible(.lineEndingConversion)
                }
            }
        }

        return .eligible(TrackedCheckoutClonePlan(
            sourceRoot: sourceRoot.resolvingSymlinksInPath().standardizedFileURL,
            commonDirectory: sourceLayout.commonDir,
            treeOID: sourceTreeOID,
            entries: entries,
            rawByteVerificationPaths: rawByteVerificationPaths,
            rawByteVerificationObjectIDs: rawByteVerificationObjectIDs,
            physicalMutationGuard: physicalMutationGuard
        ))
    }

    /// The freshly created worktree, pinned by directory identity and by its own Git metadata
    /// so verification and fallback commands can never be redirected to another checkout.
    struct TrackedCheckoutCloneTarget {
        let url: URL
        let layout: GitRepositoryLayout
        let identity: GitWorktreeTrackedCheckoutClone.DirectoryIdentity
        let admittedDirectories: DomainMutationWorktreeDirectories?
    }

    /// Materializes and verifies a `--no-checkout` worktree. Once Git has published the
    /// worktree it is finished (clone or ordinary fallback) even if the caller is cancelled,
    /// so it is never left without an index.
    func completeTrackedCheckoutClone(
        plan: TrackedCheckoutClonePlan,
        destinationURL: URL
    ) async throws -> GitWorktreeCheckoutReport {
        #if DEBUG
            let clone = trackedCheckoutCloneSyscallForTesting ?? GitWorktreeFileCloner.systemClone
        #else
            let clone = GitWorktreeFileCloner.systemClone
        #endif
        // Fail closed unless the destination is a real directory whose gitfile points into this
        // repository's linked-worktree metadata.
        let worktreesDirectory = plan.commonDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("worktrees", isDirectory: true)
        guard let identity = GitWorktreeTrackedCheckoutClone.directoryIdentity(destinationURL),
              let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: destinationURL),
              layout.isLinkedWorktree,
              layout.commonDir.resolvingSymlinksInPath().standardizedFileURL.path
              == plan.commonDirectory.resolvingSymlinksInPath().standardizedFileURL.path,
              Self.isPath(layout.gitDir.resolvingSymlinksInPath(), equalToOrInside: worktreesDirectory)
        else {
            throw GitError(
                message: "created worktree at \(destinationURL.path) could not be verified before cloning; it was left without a checkout"
            )
        }
        let admittedDirectories = try plan.physicalMutationGuard.value?.openCreatedWorktreeDirectories(
            sourcePath: plan.sourceRoot.path,
            destinationPath: destinationURL.path,
            destinationDevice: UInt64(identity.device),
            destinationInode: UInt64(identity.inode)
        )
        let target = TrackedCheckoutCloneTarget(
            url: destinationURL,
            layout: layout,
            identity: identity,
            admittedDirectories: admittedDirectories
        )
        return try await Task.detached(priority: .userInitiated) { [self] in
            try await finishTrackedCheckoutClone(plan: plan, target: target, clone: clone)
        }.value
    }

    nonisolated static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }

    nonisolated static func ensureTrackedCloneTargetIdentity(_ target: TrackedCheckoutCloneTarget) throws {
        guard GitWorktreeTrackedCheckoutClone.directoryIdentity(target.url) == target.identity else {
            throw GitError(
                message: "worktree at \(target.url.path) changed identity during tracked clone; refusing to run Git there"
            )
        }
    }

    nonisolated func finishTrackedCheckoutClone(
        plan: TrackedCheckoutClonePlan,
        target: TrackedCheckoutCloneTarget,
        clone: @escaping GitWorktreeFileCloner.CloneSyscall
    ) async throws -> GitWorktreeCheckoutReport {
        let clock = ContinuousClock()
        let materializationStarted = clock.now
        var verificationStarted: ContinuousClock.Instant?
        let failureReason: String
        do {
            let summary = try GitWorktreeTrackedCheckoutClone.materialize(
                entries: plan.entries,
                sourceRoot: plan.sourceRoot,
                destinationRoot: target.url,
                destinationRootIdentity: target.identity,
                admittedDirectories: target.admittedDirectories,
                revalidate: {
                    if let admittedDirectories = target.admittedDirectories {
                        try admittedDirectories.revalidate()
                    } else {
                        try plan.physicalMutationGuard.value?.revalidate()
                    }
                },
                clone: clone
            )
            let verificationStart = clock.now
            verificationStarted = verificationStart
            if let mismatch = try await verifyClonedCheckout(target: target, plan: plan) {
                failureReason = mismatch
            } else {
                return GitWorktreeCheckoutReport(
                    strategy: .cloned,
                    clonedFileCount: summary.regularFileCount,
                    symbolicLinkCount: summary.symbolicLinkCount,
                    clonedByteCount: summary.byteCount,
                    materializationMilliseconds: Self.milliseconds(verificationStart - materializationStarted),
                    verificationMilliseconds: Self.milliseconds(clock.now - verificationStart)
                )
            }
        } catch let error as DomainMutationPathFenceError {
            // The authorized roots changed; writing a fallback checkout would be unsafe too.
            throw error
        } catch {
            failureReason = String(describing: error)
        }
        let fallbackStart = verificationStarted ?? clock.now
        try await resetFailedTrackedCheckoutClone(target: target, plan: plan, reason: failureReason)
        return GitWorktreeCheckoutReport(
            strategy: .checkoutFallback,
            fallbackReason: failureReason,
            materializationMilliseconds: Self.milliseconds(fallbackStart - materializationStarted),
            verificationMilliseconds: Self.milliseconds(clock.now - fallbackStart)
        )
    }

    /// Builds the index from `HEAD` and proves the cloned files match it. `read-tree` leaves
    /// zeroed stat data, so `update-index --refresh` re-hashes every file and exits non-zero on
    /// any content, executable-bit, or symlink mismatch (`-q` would mask that exit status).
    nonisolated func verifyClonedCheckout(
        target: TrackedCheckoutCloneTarget,
        plan: TrackedCheckoutClonePlan
    ) async throws -> String? {
        try Self.ensureTrackedCloneTargetIdentity(target)
        func git(_ args: [String], stdin: Data? = nil) async throws -> (String, String, Int32) {
            try await runGit(
                args,
                at: target.url,
                env: GitWorktreeTrackedCheckoutClone.gitEnvironment,
                stdin: stdin,
                repositoryBinding: .exactWorktree(target.layout)
            )
        }
        if !plan.rawByteVerificationPaths.isEmpty {
            let (hashes, _, hashesExitCode) = try await git(
                ["hash-object", "--no-filters", "--stdin-paths"],
                stdin: Data((plan.rawByteVerificationPaths.joined(separator: "\n") + "\n").utf8)
            )
            guard hashesExitCode == 0,
                  hashes.split(separator: "\n").map(String.init) == plan.rawByteVerificationObjectIDs
            else { return "cloned bytes differ from checkout bytes for line-ending-normalized files" }
        }
        let (headTree, _, headTreeExitCode) = try await git(["rev-parse", "--verify", "--quiet", "HEAD^{tree}"])
        guard headTreeExitCode == 0,
              headTree.trimmingCharacters(in: .whitespacesAndNewlines) == plan.treeOID
        else { return "target HEAD does not resolve to the cloned tree" }
        let (_, readTreeError, readTreeExitCode) = try await git(["read-tree", "HEAD"])
        guard readTreeExitCode == 0 else { return "read-tree failed: \(readTreeError)" }
        let (_, _, refreshExitCode) = try await git(["update-index", "--refresh"])
        guard refreshExitCode == 0 else { return "index refresh found files that differ from the target tree" }
        let (status, _, statusExitCode) = try await git(
            ["status", "--porcelain=v2", "-z", "--untracked-files=all"]
        )
        guard statusExitCode == 0, status.isEmpty else { return "cloned worktree status is not clean" }
        return nil
    }

    /// Replaces a failed clone with Git's own checkout inside the new worktree only. The
    /// source worktree, branches, and other worktrees are never touched; a fallback that
    /// cannot be verified clean fails loudly and leaves the worktree in place for inspection.
    nonisolated func resetFailedTrackedCheckoutClone(
        target: TrackedCheckoutCloneTarget,
        plan: TrackedCheckoutClonePlan,
        reason: String
    ) async throws {
        if let admittedDirectories = target.admittedDirectories {
            try admittedDirectories.revalidate()
        } else {
            try plan.physicalMutationGuard.value?.revalidate()
        }
        try Self.ensureTrackedCloneTargetIdentity(target)
        func git(_ args: [String]) async throws -> (String, String, Int32) {
            try await runGit(
                args,
                at: target.url,
                env: GitWorktreeTrackedCheckoutClone.gitEnvironment,
                repositoryBinding: .exactWorktree(target.layout)
            )
        }
        let destinationPath = target.url.path
        // Empty the new worktree's index first: refreshed stat data could otherwise make
        // `reset --hard` keep a cloned file whose raw bytes differ from Git's checkout.
        var (_, resetError, resetExitCode) = try await git(["read-tree", "--empty"])
        if resetExitCode == 0 {
            (_, resetError, resetExitCode) = try await git(["reset", "--quiet", "--hard", "HEAD"])
        }
        guard resetExitCode == 0 else {
            throw GitError(
                message: "worktree checkout fallback failed at \(destinationPath): git reset --hard failed (\(resetError.trimmingCharacters(in: .whitespacesAndNewlines))) after tracked clone failure: \(reason)"
            )
        }
        let (status, statusError, statusExitCode) = try await git(
            ["status", "--porcelain=v2", "-z", "--untracked-files=all"]
        )
        guard statusExitCode == 0, status.isEmpty else {
            let statusSummary = status.split(separator: "\0").prefix(5).joined(separator: "; ")
            throw GitError(
                message: "worktree checkout fallback left \(destinationPath) unclean after tracked clone failure (\(reason)): \(statusSummary)\(statusError)"
            )
        }
    }

    /// Refuses requests that `git worktree add` would deterministically reject. Runs under the
    /// repository's worktree mutation lock and before any creation side effect, so a refusal here
    /// proves this request created nothing. Races with Git processes outside RepoPrompt still
    /// surface from `git worktree add` itself, after the commit fence.
    func validateWorktreeCreatePreconditions(
        _ request: GitWorktreeCreateRequest,
        at repoURL: URL
    ) async throws {
        let branch = request.branch.flatMap { $0.isEmpty ? nil : $0 }
        if let branch {
            // `-b` never overwrites an existing branch, with or without `--force`.
            let (_, _, exitCode) = try await runGit(
                ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"],
                at: repoURL
            )
            if exitCode == 0 {
                throw Self.worktreeCreateRefusal(
                    "a branch named '\(branch)' already exists; choose a new branch name, or bind the worktree that has it checked out",
                    branchExists: true,
                    request: request,
                    repoURL: repoURL
                )
            }
        }
        // Without `-b`/`--detach`, Git may DWIM a remote-tracking branch name; leave that to Git.
        if let baseRef = request.baseRef, !baseRef.isEmpty, branch != nil || request.detach {
            // Like `git worktree add`, a lone "-" names the previously checked-out ref.
            let resolvableRef = baseRef == "-" ? "@{-1}" : baseRef
            let resolves: Bool
            if resolvableRef.hasPrefix("-") {
                resolves = false
            } else {
                let (_, _, exitCode) = try await runGit(
                    ["rev-parse", "--verify", "--quiet", "\(resolvableRef)^{commit}"],
                    at: repoURL
                )
                resolves = exitCode == 0
            }
            guard resolves else {
                throw Self.worktreeCreateRefusal(
                    "base ref '\(baseRef)' does not resolve to a commit",
                    request: request,
                    repoURL: repoURL
                )
            }
        }
        // Git accepts an existing empty directory; anything else at the destination is refused.
        let destinationPath = request.path.standardizedFileURL.path
        if let attributes = try? FileManager.default.attributesOfItem(atPath: destinationPath) {
            let isDirectory = (attributes[.type] as? FileAttributeType) == .typeDirectory
            let isEmptyDirectory = isDirectory
                && ((try? FileManager.default.contentsOfDirectory(atPath: destinationPath).isEmpty) ?? false)
            guard isEmptyDirectory else {
                throw Self.worktreeCreateRefusal(
                    "destination path is occupied",
                    request: request,
                    repoURL: repoURL
                )
            }
        }
    }

    /// A refusal proven before any creation side effect, naming the repository Git would run in and the request.
    static func worktreeCreateRefusal(
        _ detail: String,
        branchExists: Bool = false,
        request: GitWorktreeCreateRequest,
        repoURL: URL
    ) -> GitError {
        GitError(
            message: "git worktree add refused before creation in repository \(repoURL.standardizedFileURL.path): \(detail). \(worktreeCreateRequestDescription(request)). Nothing was created.",
            worktreeCreateFailure: GitWorktreeCreateFailure(refusedBeforeCreation: true, branchExists: branchExists)
        )
    }

    /// Git's own `worktree add` failure, past the commit fence: it makes no claim about what was created.
    static func worktreeAddFailure(
        stderr: String,
        exitCode: Int32,
        request: GitWorktreeCreateRequest,
        repoURL: URL
    ) -> GitError {
        let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        // Git's own report, matched on its stderr rather than on the message below.
        let branchExists = request.branch.map { !$0.isEmpty && stderr.contains("a branch named '\($0)' already exists") } ?? false
        return GitError(
            message: "git worktree add failed in repository \(repoURL.standardizedFileURL.path): \(reason.isEmpty ? "git exited with status \(exitCode)" : reason). \(worktreeCreateRequestDescription(request)).",
            worktreeCreateFailure: GitWorktreeCreateFailure(refusedBeforeCreation: false, branchExists: branchExists)
        )
    }

    /// The requested branch, base ref, and destination. An omitted base ref is Git's default rather than a claim
    /// about HEAD; a lone "-" keeps the caller's spelling.
    static func worktreeCreateRequestDescription(_ request: GitWorktreeCreateRequest) -> String {
        let branch = request.branch.flatMap { $0.isEmpty ? nil : "branch '\($0)'" }
            ?? (request.detach ? "branch omitted (detached)" : "branch omitted")
        let baseRef = switch request.baseRef {
        case nil, ""?: "base ref (omitted; Git default)"
        case "-"?: "base ref '-' (@{-1}, the previously checked-out branch)"
        case let baseRef?: "base ref '\(baseRef)'"
        }
        return "Request: \(branch), \(baseRef), destination \(request.path.standardizedFileURL.path)"
    }

    static func canonicalizedAppManagedRequestAtMutationBoundary(
        _ request: GitWorktreeCreateRequest
    ) throws -> GitWorktreeCreateRequest {
        guard !request.allowExternalPath, let appManagedContainer = request.appManagedContainer else {
            return request
        }
        guard let canonicalContainer = DomainMutationPathFence.canonicalPath(appManagedContainer.path),
              let canonicalDestination = DomainMutationPathFence.canonicalPath(request.path.path)
        else {
            throw GitError(
                message: "app-managed worktree destination could not be resolved safely: \(request.path.path)"
            )
        }
        let containerPrefix = canonicalContainer.hasSuffix("/") ? canonicalContainer : canonicalContainer + "/"
        guard canonicalDestination == canonicalContainer || canonicalDestination.hasPrefix(containerPrefix) else {
            throw GitError(message: "app-managed worktree destination resolved outside its managed container: \(request.path.path)")
        }
        return GitWorktreeCreateRequest(
            path: URL(fileURLWithPath: canonicalDestination, isDirectory: true),
            branch: request.branch,
            baseRef: request.baseRef,
            detach: request.detach,
            force: request.force,
            lockReason: request.lockReason,
            allowExternalPath: request.allowExternalPath,
            appManagedContainer: URL(fileURLWithPath: canonicalContainer, isDirectory: true),
            mainWorktreeRoot: request.mainWorktreeRoot,
            knownWorktreeRoots: request.knownWorktreeRoots,
            copyWorktreeIncludeFiles: request.copyWorktreeIncludeFiles,
            copyWorktreeIncludeUntrackedFiles: request.copyWorktreeIncludeUntrackedFiles,
            cloneTrackedCheckout: request.cloneTrackedCheckout
        )
    }

    static func canonicalPathSet(_ paths: [URL]) -> Set<String> {
        Set(paths.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
    }

    static func isPath(_ path: URL, equalToOrInside root: URL) -> Bool {
        StandardizedPath.isDescendant(
            StandardizedPath.absolute(path.path),
            of: StandardizedPath.absolute(root.path)
        )
    }
}
