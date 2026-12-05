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
    func resolveGitBlobRepository(containing workspaceRoot: URL) async throws -> GitRepositoryLayout? {
        guard let repositoryRoot = try await findGitRoot(from: workspaceRoot) else { return nil }
        let standardizedRoot = repositoryRoot.standardizedFileURL
        let key = standardizedRoot.path
        let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: standardizedRoot)
        if let layout {
            cacheLayout(layout, forKey: key)
        } else {
            worktreeLayoutCache.removeValue(forKey: key)
        }
        return layout
    }

    // MARK: - Bounded Worktree Initialization Authority

    func resolveTreeOID(
        _ ref: String,
        in layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitObjectID {
        guard !ref.isEmpty, ref.utf8.count <= 4096, !ref.utf8.contains(0) else {
            throw GitWorktreeInitializationError.malformedOutput("invalid tree reference")
        }
        let format = try await boundedObjectFormat(in: layout, priority: priority, timeout: .seconds(5))
        let data = try await runBoundedAuthorityGit(
            ["rev-parse", "--verify", "--end-of-options", "\(ref)^{tree}"],
            layout: layout,
            limits: .delta,
            priority: priority,
            family: .treeResolution
        )
        guard let value = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitWorktreeInitializationError.malformedOutput("tree object ID is not UTF-8")
        }
        return try GitObjectID(objectFormat: format, lowercaseHex: value)
    }

    func listTree(
        _ treeOID: GitObjectID,
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        limits: GitWorktreeInitializationLimits = .treeInventory,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitTreeInventorySnapshot {
        var args = [
            "ls-tree", "-r", "-t", "-z", "--full-tree",
            "--format=%(objectmode) %(objecttype) %(objectname)%x09%(path)",
            treeOID.lowercaseHex
        ]
        appendLiteralPrefix(prefix, to: &args)
        let data = try await runBoundedAuthorityGit(
            args,
            layout: layout,
            limits: limits,
            priority: priority,
            family: .treeInventory
        )
        return try GitTreeInventoryParser.parseTreeInventory(
            data,
            treeOID: treeOID,
            rootPrefix: prefix,
            limits: limits
        )
    }

    /// Captures a loaded-root tree inventory without aggregating stdout or
    /// imposing a repository-cardinality ceiling. The returned descriptor-bound
    /// spool is evidence only; callers must separately preserve authority and
    /// currentness fences around its consumption.
    func spoolLoadedRootTreeInventory(
        _ treeOID: GitObjectID,
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        resourcePolicy: GitRawOutputSpoolResourcePolicy = .default,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitLoadedRootTreeInventorySpool {
        let objectFormat = try await boundedObjectFormat(
            in: layout,
            priority: priority,
            timeout: resourcePolicy.activityTimeout
        )
        guard objectFormat == treeOID.objectFormat else {
            throw GitWorktreeInitializationError.malformedOutput("tree object format changed")
        }
        var arguments = [
            "ls-tree", "-r", "-t", "-z", "--full-tree",
            "--format=%(objectmode) %(objecttype) %(objectname)%x09%(path)",
            treeOID.lowercaseHex
        ]
        appendLiteralPrefix(prefix, to: &arguments)
        let environment = await Self.capabilityBoundObjectReadEnvironment(
            baseEnvironment: processEnvironment(),
            layout: layout
        )
        let rawOutput = try await runSpoolingAuthorityGit(
            arguments,
            layout: layout,
            environment: environment,
            resourcePolicy: resourcePolicy,
            priority: priority,
            family: .treeInventory
        )
        do {
            return try GitLoadedRootTreeInventorySpool(
                rawOutput: rawOutput,
                stdoutSHA256: rawOutput.sha256Digest(),
                treeOID: treeOID,
                rootPrefix: prefix
            )
        } catch {
            // Dropping the only lease unlinks the spool directory.
            throw error
        }
    }

    func diffTrees(
        baseTreeOID: GitObjectID,
        targetTreeOID: GitObjectID,
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        limits: GitWorktreeInitializationLimits = .delta,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> [GitTreeDeltaRecord] {
        guard baseTreeOID.objectFormat == targetTreeOID.objectFormat else {
            throw GitWorktreeInitializationError.malformedOutput("tree object formats differ")
        }
        var args = [
            "diff-tree", "-r", "--raw", "-z", "--no-commit-id",
            "--find-renames", "--find-copies", "--no-ext-diff",
            baseTreeOID.lowercaseHex, targetTreeOID.lowercaseHex
        ]
        appendLiteralPrefix(prefix, to: &args)
        let data = try await runBoundedAuthorityGit(
            args,
            layout: layout,
            limits: limits,
            priority: priority,
            family: .treeDelta
        )
        return try GitTreeInventoryParser.parseTreeDelta(
            data,
            objectFormat: baseTreeOID.objectFormat,
            rootPrefix: prefix,
            limits: limits
        )
    }

    func indexManifest(
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        limits: GitWorktreeInitializationLimits = .index,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitIndexManifest {
        let format = try await boundedObjectFormat(in: layout, priority: priority, timeout: limits.commandTimeout)
        let sparseLimits = GitWorktreeInitializationLimits(
            maximumRecordCount: 1,
            maximumOutputBytes: 16,
            maximumPathUTF8Bytes: 16,
            maximumPathDepth: 1,
            commandTimeout: limits.commandTimeout
        )
        let sparseData = try await runBoundedAuthorityGit(
            ["config", "--bool", "-z", "--get", "core.sparseCheckout"],
            layout: layout,
            limits: sparseLimits,
            priority: priority,
            family: .authorityMetadata,
            allowedExitCodes: [0, 1]
        )
        let sparseCheckoutEnabled: Bool
        if sparseData.isEmpty {
            sparseCheckoutEnabled = false
        } else if sparseData == Data("true\0".utf8) {
            sparseCheckoutEnabled = true
        } else if sparseData == Data("false\0".utf8) {
            sparseCheckoutEnabled = false
        } else {
            throw GitWorktreeInitializationError.malformedOutput("invalid core.sparseCheckout boolean")
        }
        var args = ["ls-files", "--stage", "-v", "-z"]
        appendLiteralPrefix(prefix, to: &args)
        let data = try await runBoundedAuthorityGit(
            args,
            layout: layout,
            limits: limits,
            priority: priority,
            family: .indexManifest
        )
        return try GitTreeInventoryParser.parseIndexManifest(
            data,
            objectFormat: format,
            rootPrefix: prefix,
            limits: limits,
            sparseCheckoutEnabled: sparseCheckoutEnabled
        )
    }

    func worktreeStatus(
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        includeUntracked: Bool = true,
        includeIgnored: Bool = true,
        limits: GitWorktreeInitializationLimits = .status,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitStatusPorcelainV2Snapshot {
        var args = [
            "status", "--porcelain=v2", "-z",
            includeUntracked ? "--untracked-files=all" : "--untracked-files=no"
        ]
        if includeIgnored {
            args.append("--ignored=matching")
        }
        appendLiteralPrefix(prefix, to: &args)
        let data = try await runBoundedAuthorityGit(
            args,
            layout: layout,
            limits: limits,
            priority: priority,
            family: .status
        )
        return try GitTreeInventoryParser.validateStatusSnapshot(
            data,
            rootPrefix: prefix,
            limits: limits
        )
    }

    // MARK: - Spill-backed target-seed Git evidence

    func writeTreeDeltaEvidence(
        baseTreeOID: GitObjectID,
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        authorityFence: GitWorkspacePendingInitializationAuthorityFence,
        attemptID: UUID,
        suppliedCreationCutProvenanceBytes: Data?,
        store: GitTargetEvidenceManifestStore,
        evidenceResourcePolicy: GitTargetEvidenceResourcePolicy = .default,
        spoolResourcePolicy: GitRawOutputSpoolResourcePolicy = .default,
        pathPolicy: GitTargetEvidencePathPolicy = .init(),
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitTargetTreeDeltaEvidenceLease {
        do {
            let targetTreeOID = authorityFence.snapshot.treeOID
            guard baseTreeOID.objectFormat == targetTreeOID.objectFormat else {
                throw GitTargetEvidenceCollectionError.malformedGitOutput(
                    "tree object formats differ"
                )
            }
            var arguments = [
                "diff-tree", "-r", "--raw", "-z", "--no-commit-id",
                "--find-renames", "--find-copies", "--no-ext-diff",
                baseTreeOID.lowercaseHex, targetTreeOID.lowercaseHex
            ]
            appendLiteralPrefix(prefix, to: &arguments)
            let sealed = try await runSealedTargetEvidenceCommand(
                arguments,
                layout: layout,
                prefix: prefix,
                authorityFence: authorityFence,
                resourcePolicy: spoolResourcePolicy,
                priority: priority,
                family: .treeDelta
            )
            let identity = try Self.targetEvidenceIdentity(
                prefix: prefix,
                authorityFence: authorityFence,
                attemptID: attemptID,
                sealedAuthority: sealed.authority,
                commandOutputDigest: sealed.commandOutputDigest,
                arguments: sealed.commandArguments,
                commandFormat: "git-diff-tree-raw-z-v2",
                baseObjectID: baseTreeOID,
                suppliedCreationCutProvenanceBytes: suppliedCreationCutProvenanceBytes,
                sparseCheckoutEnabled: nil
            )
            let writer = try store.makeTreeDeltaWriter(
                identity: identity,
                resourcePolicy: evidenceResourcePolicy
            )
            do {
                var parser = GitTargetTreeDeltaStreamingParser(
                    objectFormat: sealed.authority.objectFormat,
                    rootPrefix: prefix,
                    pathPolicy: pathPolicy
                ) { record in
                    try await writer.append(record)
                }
                try await Self.consume(sealed.rawOutput, with: &parser)
                return try await writer.finish()
            } catch {
                await writer.cancel()
                throw error
            }
        } catch {
            throw Self.targetEvidenceCollectionError(error)
        }
    }

    func writeIndexEvidence(
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        authorityFence: GitWorkspacePendingInitializationAuthorityFence,
        attemptID: UUID,
        suppliedCreationCutProvenanceBytes: Data?,
        store: GitTargetEvidenceManifestStore,
        evidenceResourcePolicy: GitTargetEvidenceResourcePolicy = .default,
        spoolResourcePolicy: GitRawOutputSpoolResourcePolicy = .default,
        pathPolicy: GitTargetEvidencePathPolicy = .init(),
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitTargetIndexEvidenceLease {
        do {
            var arguments = [
                "ls-files", "--stage", "-v", "-z"
            ]
            appendLiteralPrefix(prefix, to: &arguments)
            let sealed = try await runSealedTargetEvidenceCommand(
                arguments,
                layout: layout,
                prefix: prefix,
                authorityFence: authorityFence,
                resourcePolicy: spoolResourcePolicy,
                priority: priority,
                family: .indexManifest
            )
            let identity = try Self.targetEvidenceIdentity(
                prefix: prefix,
                authorityFence: authorityFence,
                attemptID: attemptID,
                sealedAuthority: sealed.authority,
                commandOutputDigest: sealed.commandOutputDigest,
                arguments: sealed.commandArguments,
                commandFormat: "git-ls-files-stage-v-z-v2",
                baseObjectID: nil,
                suppliedCreationCutProvenanceBytes: suppliedCreationCutProvenanceBytes,
                sparseCheckoutEnabled: sealed.authority.sparseCheckoutEnabled
            )
            let writer = try store.makeIndexWriter(
                identity: identity,
                resourcePolicy: evidenceResourcePolicy
            )
            do {
                var parser = GitTargetIndexStreamingParser(
                    objectFormat: sealed.authority.objectFormat,
                    rootPrefix: prefix,
                    pathPolicy: pathPolicy
                ) { record in
                    try await writer.append(record)
                }
                try await Self.consume(sealed.rawOutput, with: &parser)
                return try await writer.finish()
            } catch {
                await writer.cancel()
                throw error
            }
        } catch {
            throw Self.targetEvidenceCollectionError(error)
        }
    }

    func writeStatusEvidence(
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        authorityFence: GitWorkspacePendingInitializationAuthorityFence,
        attemptID: UUID,
        suppliedCreationCutProvenanceBytes: Data?,
        store: GitTargetEvidenceManifestStore,
        includeUntracked: Bool = true,
        includeIgnored: Bool = true,
        evidenceResourcePolicy: GitTargetEvidenceResourcePolicy = .default,
        spoolResourcePolicy: GitRawOutputSpoolResourcePolicy = .default,
        pathPolicy: GitTargetEvidencePathPolicy = .init(),
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitTargetStatusEvidenceLease {
        do {
            var arguments = [
                "status", "--porcelain=v2", "-z",
                includeUntracked ? "--untracked-files=all" : "--untracked-files=no"
            ]
            if includeIgnored { arguments.append("--ignored=matching") }
            appendLiteralPrefix(prefix, to: &arguments)
            let sealed = try await runSealedTargetEvidenceCommand(
                arguments,
                layout: layout,
                prefix: prefix,
                authorityFence: authorityFence,
                resourcePolicy: spoolResourcePolicy,
                priority: priority,
                family: .status
            )
            let identity = try Self.targetEvidenceIdentity(
                prefix: prefix,
                authorityFence: authorityFence,
                attemptID: attemptID,
                sealedAuthority: sealed.authority,
                commandOutputDigest: sealed.commandOutputDigest,
                arguments: sealed.commandArguments,
                commandFormat: "git-status-porcelain-v2-z-v2",
                baseObjectID: nil,
                suppliedCreationCutProvenanceBytes: suppliedCreationCutProvenanceBytes,
                sparseCheckoutEnabled: nil
            )
            let writer = try store.makeStatusWriter(
                identity: identity,
                resourcePolicy: evidenceResourcePolicy
            )
            do {
                var parser = GitTargetStatusPorcelainV2StreamingParser(
                    rootPrefix: prefix,
                    pathPolicy: pathPolicy
                ) { record in
                    try await writer.append(record)
                }
                try await Self.consume(sealed.rawOutput, with: &parser)
                return try await writer.finish()
            } catch {
                await writer.cancel()
                throw error
            }
        } catch {
            throw Self.targetEvidenceCollectionError(error)
        }
    }

    struct GitTargetEvidenceSealedAuthority: Equatable {
        let physicalWorktree: GitTargetEvidenceFileSystemIdentity
        let repositoryCommonDirectory: GitTargetEvidenceFileSystemIdentity
        let repositoryGitDirectory: GitTargetEvidenceFileSystemIdentity
        let objectFormat: GitObjectFormat
        let headCommitOID: GitObjectID
        let headTreeOID: GitObjectID
        let indexGeneration: String
        let sparseCheckoutEnabled: Bool
        let environmentIdentity: Data
    }

    struct GitTargetEvidenceSealedCommand {
        let rawOutput: GitRawOutputSpoolLease
        let authority: GitTargetEvidenceSealedAuthority
        let commandOutputDigest: Data
        let commandArguments: [String]
    }

    func runSealedTargetEvidenceCommand(
        _ arguments: [String],
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        authorityFence: GitWorkspacePendingInitializationAuthorityFence,
        resourcePolicy: GitRawOutputSpoolResourcePolicy,
        priority: GitProcessAdmissionPriority,
        family: GitProcessCommandFamily
    ) async throws -> GitTargetEvidenceSealedCommand {
        try await validateTargetEvidenceFence(
            authorityFence,
            layout: layout,
            prefix: prefix
        )
        let environment = await Self.capabilityBoundObjectReadEnvironment(
            baseEnvironment: processEnvironment(),
            layout: layout
        )
        let environmentIdentity = Self.targetEvidenceEnvironmentIdentity(environment)
        let before = try await targetEvidenceAuthorityCapture(
            layout: layout,
            environment: environment,
            environmentIdentity: environmentIdentity,
            priority: priority,
            timeout: resourcePolicy.activityTimeout
        )
        guard before.objectFormat == authorityFence.snapshot.objectFormat,
              before.headCommitOID == authorityFence.snapshot.headCommitOID,
              before.headTreeOID == authorityFence.snapshot.treeOID,
              before.indexGeneration == authorityFence.snapshot.indexGeneration
        else { throw GitTargetEvidenceCollectionError.authorityChanged }

        #if DEBUG
            if let targetEvidenceDidSealBeforeCommandHandlerForTesting {
                try await targetEvidenceDidSealBeforeCommandHandlerForTesting()
            }
        #endif

        let commandArguments = Self.targetEvidenceGitArguments(arguments)
        let rawOutput = try await runSpoolingAuthorityGit(
            commandArguments,
            layout: layout,
            environment: environment,
            resourcePolicy: resourcePolicy,
            priority: priority,
            family: family
        )
        let commandOutputDigest = try rawOutput.sha256Digest()
        let after = try await targetEvidenceAuthorityCapture(
            layout: layout,
            environment: environment,
            environmentIdentity: environmentIdentity,
            priority: priority,
            timeout: resourcePolicy.activityTimeout
        )
        guard before == after else {
            throw GitTargetEvidenceCollectionError.authorityChanged
        }
        try await validateTargetEvidenceFence(
            authorityFence,
            layout: layout,
            prefix: prefix
        )
        return GitTargetEvidenceSealedCommand(
            rawOutput: rawOutput,
            authority: before,
            commandOutputDigest: commandOutputDigest,
            commandArguments: commandArguments
        )
    }

    func validateTargetEvidenceFence(
        _ fence: GitWorkspacePendingInitializationAuthorityFence,
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix
    ) async throws {
        guard fence.targetLayout == layout,
              fence.repositoryRelativeRootPrefix == prefix,
              fence.snapshot.repositoryRelativeRootPrefix == prefix,
              fence.repositoryKey == GitWorkspaceAuthorityRepositoryKey(layout: layout),
              await workspaceStateAuthority.pendingInitializationAuthorityFenceIsCurrent(fence)
        else { throw GitTargetEvidenceCollectionError.authorityChanged }
    }

    func targetEvidenceAuthorityCapture(
        layout: GitRepositoryLayout,
        environment: [String: String],
        environmentIdentity: Data,
        priority: GitProcessAdmissionPriority,
        timeout: Duration
    ) async throws -> GitTargetEvidenceSealedAuthority {
        let physicalWorktree = try GitTargetEvidenceFileSystemIdentity(url: layout.workTreeRoot)
        let repositoryCommonDirectory = try GitTargetEvidenceFileSystemIdentity(url: layout.commonDir)
        let repositoryGitDirectory = try GitTargetEvidenceFileSystemIdentity(url: layout.gitDir)
        let objectFormatData = try await runTargetEvidenceMetadataGit(
            ["rev-parse", "--show-object-format"],
            layout: layout,
            environment: environment,
            priority: priority,
            timeout: timeout,
            family: .treeResolution
        )
        guard let objectFormatValue = String(data: objectFormatData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitTargetEvidenceCollectionError.malformedGitOutput(
                "object format is not UTF-8"
            )
        }
        let objectFormat: GitObjectFormat
        do {
            objectFormat = try GitObjectFormat(gitValue: objectFormatValue)
        } catch {
            throw GitTargetEvidenceCollectionError.malformedGitOutput(
                "unsupported object format"
            )
        }
        let headCommitData = try await runTargetEvidenceMetadataGit(
            ["rev-parse", "--verify", "--end-of-options", "HEAD^{commit}"],
            layout: layout,
            environment: environment,
            priority: priority,
            timeout: timeout,
            family: .treeResolution
        )
        guard let headCommitValue = String(data: headCommitData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitTargetEvidenceCollectionError.malformedGitOutput(
                "HEAD commit object ID is not UTF-8"
            )
        }
        let headCommitOID = try GitObjectID(
            objectFormat: objectFormat,
            lowercaseHex: headCommitValue
        )
        let treeData = try await runTargetEvidenceMetadataGit(
            ["rev-parse", "--verify", "--end-of-options", "HEAD^{tree}"],
            layout: layout,
            environment: environment,
            priority: priority,
            timeout: timeout,
            family: .treeResolution
        )
        guard let treeValue = String(data: treeData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitTargetEvidenceCollectionError.malformedGitOutput(
                "HEAD tree object ID is not UTF-8"
            )
        }
        let headTreeOID = try GitObjectID(
            objectFormat: objectFormat,
            lowercaseHex: treeValue
        )
        let sparseData = try await runTargetEvidenceMetadataGit(
            ["config", "--bool", "-z", "--get", "core.sparseCheckout"],
            layout: layout,
            environment: environment,
            priority: priority,
            timeout: timeout,
            family: .authorityMetadata,
            allowedExitCodes: [0, 1]
        )
        let sparseCheckoutEnabled: Bool
        if sparseData.isEmpty || sparseData == Data("false\0".utf8) {
            sparseCheckoutEnabled = false
        } else if sparseData == Data("true\0".utf8) {
            sparseCheckoutEnabled = true
        } else {
            throw GitTargetEvidenceCollectionError.malformedGitOutput(
                "invalid core.sparseCheckout boolean"
            )
        }
        let finalPhysicalWorktree = try GitTargetEvidenceFileSystemIdentity(url: layout.workTreeRoot)
        let finalRepositoryCommonDirectory = try GitTargetEvidenceFileSystemIdentity(url: layout.commonDir)
        let finalRepositoryGitDirectory = try GitTargetEvidenceFileSystemIdentity(url: layout.gitDir)
        guard physicalWorktree == finalPhysicalWorktree,
              repositoryCommonDirectory == finalRepositoryCommonDirectory,
              repositoryGitDirectory == finalRepositoryGitDirectory
        else { throw GitTargetEvidenceCollectionError.authorityChanged }
        return try GitTargetEvidenceSealedAuthority(
            physicalWorktree: physicalWorktree,
            repositoryCommonDirectory: repositoryCommonDirectory,
            repositoryGitDirectory: repositoryGitDirectory,
            objectFormat: objectFormat,
            headCommitOID: headCommitOID,
            headTreeOID: headTreeOID,
            indexGeneration: Self.targetEvidenceIndexGeneration(layout: layout),
            sparseCheckoutEnabled: sparseCheckoutEnabled,
            environmentIdentity: environmentIdentity
        )
    }

    func runTargetEvidenceMetadataGit(
        _ arguments: [String],
        layout: GitRepositoryLayout,
        environment: [String: String],
        priority: GitProcessAdmissionPriority,
        timeout: Duration,
        family: GitProcessCommandFamily,
        allowedExitCodes: Set<Int32> = [0]
    ) async throws -> Data {
        let admissionDeadline = priority == .rootBootstrap || priority == .userInitiatedAuthority
            ? Self.gitAdmissionDeadline(after: timeout)
            : nil
        let admissionLease = try await processAdmissionController.acquire(
            repositoryKey: layout.commonDir.standardizedFileURL.path,
            priority: priority,
            deadline: admissionDeadline
        )
        let hostAdmission = HostGitAdmissionContext(deadline: admissionDeadline)
        do {
            try Task.checkCancellation()
            let (stdout, stderr, exitCode) = try await runAdmittedGitData(
                Self.targetEvidenceGitArguments(arguments),
                at: layout.workTreeRoot,
                environment: environment,
                stdin: nil,
                diagnosticRepositoryPath: layout.workTreeRoot.standardizedFileURL.path,
                processQueueWaitMicroseconds: admissionLease.queueWaitMicroseconds,
                stdoutByteLimit: 4096,
                stderrByteLimit: 64 * 1024,
                admissionPriority: priority,
                commandFamily: family,
                commandTimeout: timeout,
                hostAdmission: hostAdmission
            )
            await processAdmissionController.release(admissionLease)
            guard allowedExitCodes.contains(exitCode) else {
                throw GitTargetEvidenceCollectionError.gitFailure(
                    exitCode: exitCode,
                    stderr: stderr
                )
            }
            return stdout
        } catch {
            await processAdmissionController.release(admissionLease)
            throw error
        }
    }

    nonisolated static func targetEvidenceIdentity(
        prefix: GitRepositoryRelativeRootPrefix,
        authorityFence: GitWorkspacePendingInitializationAuthorityFence,
        attemptID: UUID,
        sealedAuthority: GitTargetEvidenceSealedAuthority,
        commandOutputDigest: Data,
        arguments: [String],
        commandFormat: String,
        baseObjectID: GitObjectID?,
        suppliedCreationCutProvenanceBytes: Data?,
        sparseCheckoutEnabled: Bool?
    ) throws -> GitTargetEvidenceArtifactIdentity {
        let snapshotDigest = targetEvidenceAuthoritySnapshotDigest(
            fence: authorityFence,
            sealedAuthority: sealedAuthority
        )
        return try GitTargetEvidenceArtifactIdentity(
            physicalWorktree: sealedAuthority.physicalWorktree,
            repositoryCommonDirectory: sealedAuthority.repositoryCommonDirectory,
            repositoryGitDirectory: sealedAuthority.repositoryGitDirectory,
            authority: GitTargetEvidenceAuthorityIdentity(
                authorityGeneration: authorityFence.lease.authorityGeneration,
                invalidationGeneration: authorityFence.lease.invalidationGeneration,
                acceptedMetadataWatermark: authorityFence.acceptedMetadataWatermark,
                attemptID: attemptID,
                snapshotDigestBytes: snapshotDigest
            ),
            commandArguments: arguments.map { Data($0.utf8) },
            commandFormatBytes: Data(commandFormat.utf8),
            environmentIdentityBytes: sealedAuthority.environmentIdentity,
            commandOutputDigestBytes: commandOutputDigest,
            repositoryRelativeRootPrefixBytes: Data(prefix.value.utf8),
            objectFormatBytes: Data(sealedAuthority.objectFormat.rawValue.utf8),
            baseObjectIDBytes: baseObjectID.map { Data($0.lowercaseHex.utf8) },
            targetObjectIDBytes: Data(sealedAuthority.headTreeOID.lowercaseHex.utf8),
            suppliedCreationCutProvenanceBytes: suppliedCreationCutProvenanceBytes,
            sparseCheckoutEnabled: sparseCheckoutEnabled
        )
    }

    nonisolated static func targetEvidenceAuthoritySnapshotDigest(
        fence: GitWorkspacePendingInitializationAuthorityFence,
        sealedAuthority: GitTargetEvidenceSealedAuthority
    ) -> Data {
        let snapshot = fence.snapshot
        var canonical = Data("git-target-evidence-sealed-authority-v3".utf8)
        for value in [
            snapshot.repositoryNamespace.rawValue,
            snapshot.objectFormat.rawValue,
            snapshot.headCommitOID.lowercaseHex,
            snapshot.treeOID.lowercaseHex,
            sealedAuthority.objectFormat.rawValue,
            sealedAuthority.headCommitOID.lowercaseHex,
            sealedAuthority.headTreeOID.lowercaseHex,
            snapshot.repositoryRelativeRootPrefix.value,
            snapshot.repositoryBindingEpoch,
            snapshot.worktreeBindingEpoch,
            snapshot.layoutGeneration,
            snapshot.indexGeneration,
            snapshot.checkoutConfigurationGeneration,
            snapshot.metadataGeneration,
            snapshot.policyIdentity.mandatoryIgnorePolicyIdentity,
            snapshot.policyIdentity.committedIgnoreControlDigest,
            snapshot.policyIdentity.configuredIgnoreAuthorityDigest,
            snapshot.policyIdentity.attributePolicyDigest,
            snapshot.policyIdentity.sparsePolicyDigest,
            sealedAuthority.indexGeneration,
            sealedAuthority.sparseCheckoutEnabled ? "true" : "false"
        ] {
            appendLengthPrefixed(Data(value.utf8), to: &canonical)
        }
        appendUInt64(fence.lease.authorityGeneration, to: &canonical)
        appendUInt64(fence.lease.invalidationGeneration, to: &canonical)
        appendUInt64(fence.acceptedMetadataWatermark, to: &canonical)
        appendLengthPrefixed(sealedAuthority.environmentIdentity, to: &canonical)
        return Data(SHA256.hash(data: canonical))
    }

    /// Global options intentionally fixed for every Git subprocess that
    /// contributes target evidence. Local repository config remains available
    /// for data semantics, but it cannot register executable status hooks or
    /// mutable acceleration caches.
    nonisolated static func targetEvidenceGitArguments(
        _ arguments: [String]
    ) -> [String] {
        let fenced = GitReadSafety.arguments(arguments)
        return fenced.starts(with: GitReadSafety.configurationArguments)
            ? fenced : GitReadSafety.configurationArguments + fenced
    }

    nonisolated static func targetEvidenceEnvironmentIdentity(
        _ environment: [String: String]
    ) -> Data {
        var canonical = Data("git-target-evidence-environment-v1".utf8)
        let boundKeys = environment.keys.filter {
            $0.hasPrefix("GIT_") || $0 == "LC_ALL" || $0 == "LANG"
        }.sorted { Data($0.utf8).lexicographicallyPrecedes(Data($1.utf8)) }
        for key in boundKeys {
            appendLengthPrefixed(Data(key.utf8), to: &canonical)
            appendLengthPrefixed(Data((environment[key] ?? "").utf8), to: &canonical)
        }
        return Data(SHA256.hash(data: canonical))
    }

    nonisolated static func targetEvidenceIndexGeneration(
        layout: GitRepositoryLayout
    ) throws -> String {
        let url = layout.gitDir.appendingPathComponent("index")
        var digest = SHA256()
        func updateLengthPrefixed(_ value: Data) {
            var length = UInt64(clamping: value.count).bigEndian
            withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }
            digest.update(data: value)
        }
        updateLengthPrefixed(Data("index".utf8))

        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0 {
            guard errno == ENOENT else {
                throw GitTargetEvidenceCollectionError.io(
                    operation: "index-open",
                    code: errno
                )
            }
            updateLengthPrefixed(Data("missing".utf8))
            return Data(digest.finalize()).map { String(format: "%02x", $0) }.joined()
        }
        defer { _ = Darwin.close(descriptor) }
        var initial = stat()
        guard fstat(descriptor, &initial) == 0 else {
            throw GitTargetEvidenceCollectionError.io(
                operation: "index-fstat",
                code: errno
            )
        }
        guard initial.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), initial.st_size >= 0 else {
            throw GitTargetEvidenceCollectionError.authorityChanged
        }
        updateLengthPrefixed(Data("regular".utf8))
        var length = UInt64(initial.st_size).bigEndian
        withUnsafeBytes(of: &length) { digest.update(bufferPointer: $0) }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try Task.checkCancellation()
            let amount = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if amount > 0 {
                digest.update(data: Data(buffer.prefix(amount)))
            } else if amount == 0 {
                break
            } else if errno != EINTR {
                throw GitTargetEvidenceCollectionError.io(
                    operation: "index-read",
                    code: errno
                )
            }
        }
        var final = stat()
        guard fstat(descriptor, &final) == 0 else {
            throw GitTargetEvidenceCollectionError.io(
                operation: "index-refstat",
                code: errno
            )
        }
        var pathStatus = stat()
        guard lstat(url.path, &pathStatus) == 0,
              initial.st_dev == final.st_dev,
              initial.st_ino == final.st_ino,
              initial.st_size == final.st_size,
              initial.st_mtimespec.tv_sec == final.st_mtimespec.tv_sec,
              initial.st_mtimespec.tv_nsec == final.st_mtimespec.tv_nsec,
              initial.st_ctimespec.tv_sec == final.st_ctimespec.tv_sec,
              initial.st_ctimespec.tv_nsec == final.st_ctimespec.tv_nsec,
              initial.st_dev == pathStatus.st_dev,
              initial.st_ino == pathStatus.st_ino
        else { throw GitTargetEvidenceCollectionError.authorityChanged }
        return Data(digest.finalize()).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func consume(
        _ lease: GitRawOutputSpoolLease,
        with parser: inout GitTargetTreeDeltaStreamingParser
    ) async throws {
        let reader = try lease.makeReader()
        while let chunk = try reader.nextChunk() {
            try await parser.consume(chunk)
        }
        try await parser.finish()
    }

    nonisolated static func consume(
        _ lease: GitRawOutputSpoolLease,
        with parser: inout GitTargetIndexStreamingParser
    ) async throws {
        let reader = try lease.makeReader()
        while let chunk = try reader.nextChunk() {
            try await parser.consume(chunk)
        }
        try await parser.finish()
    }

    nonisolated static func consume(
        _ lease: GitRawOutputSpoolLease,
        with parser: inout GitTargetStatusPorcelainV2StreamingParser
    ) async throws {
        let reader = try lease.makeReader()
        while let chunk = try reader.nextChunk() {
            try await parser.consume(chunk)
        }
        try await parser.finish()
    }

    nonisolated static func targetEvidenceCollectionError(_ error: any Error) -> any Error {
        if error is CancellationError { return CancellationError() }
        if let error = error as? GitTargetEvidenceCollectionError { return error }
        if let error = error as? GitTargetEvidenceManifestError {
            return GitTargetEvidenceCollectionError.artifact(error)
        }
        if let error = error as? GitRawOutputSpoolError {
            return GitTargetEvidenceCollectionError.spool(error)
        }
        if let error = error as? GitProcessAdmissionError {
            return GitTargetEvidenceCollectionError.admission(error)
        }
        if let error = error as? GitWorktreeInitializationError {
            return GitTargetEvidenceCollectionError.gitInitialization(error)
        }
        if let error = error as? ProcessLauncherError {
            let failure = error.processLaunchFailure
            return GitTargetEvidenceCollectionError.processLaunch(
                domain: failure.domain,
                code: failure.code
            )
        }
        if let error = error as? GitProcessCaptureError {
            return switch error {
            case .timedOut:
                GitTargetEvidenceCollectionError.activityTimeout
            case .stdoutByteLimitExceeded:
                GitTargetEvidenceCollectionError.processCapture(.stdoutLimitExceeded)
            case .stderrByteLimitExceeded:
                GitTargetEvidenceCollectionError.processCapture(.stderrLimitExceeded)
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain || nsError.domain == NSCocoaErrorDomain {
            return GitTargetEvidenceCollectionError.processLaunch(
                domain: nsError.domain,
                code: nsError.code
            )
        }
        return error
    }

    func authorityMetadata(
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        priority: GitProcessAdmissionPriority = .rootBootstrap,
        cacheMode: GitPrefixControlEvidenceCacheMode = .automatic
    ) async throws -> GitWorkspaceAuthorityMetadata {
        #if DEBUG
            let authorityMetadataSpan = WorktreeStartupPreparationInstrumentation.currentRecorder?
                .begin(.authorityMetadataGit)
            defer { authorityMetadataSpan?.end() }
        #endif
        let format = try await boundedObjectFormat(in: layout, priority: priority, timeout: .seconds(5))
        let headCommit = try await boundedObjectID(
            "HEAD^{commit}",
            objectFormat: format,
            layout: layout,
            priority: priority
        )
        let tree = try await boundedObjectID(
            "HEAD^{tree}",
            objectFormat: format,
            layout: layout,
            priority: priority
        )
        let indexedGitlinkData = try await indexedGitlinkAuthorityData(
            layout: layout,
            priority: priority
        )
        let indexedGitlinkPaths = try Self.indexedGitlinkPaths(
            from: indexedGitlinkData,
            objectFormat: format
        )
        let configLimits = GitWorktreeInitializationLimits(
            maximumRecordCount: 4096,
            maximumOutputBytes: 1024 * 1024,
            commandTimeout: .seconds(5)
        )
        let configData = try await runBoundedAuthorityGit(
            [
                "config", "--null", "--show-origin", "--get-regexp",
                "^(core\\.(autocrlf|eol|attributesfile|excludesfile|sparsecheckout|sparsecheckoutcone)|filter\\.)"
            ],
            layout: layout,
            limits: configLimits,
            priority: priority,
            family: .authorityMetadata,
            allowedExitCodes: [0, 1]
        )
        // Configured authority paths are operational metadata only. Reusable
        // policy identity carries their resolved contents below, never the
        // machine-local absolute path stored in Git config.
        let rootNeutralPolicyConfigData = try await runBoundedAuthorityGit(
            [
                "config", "--null", "--get-regexp",
                "^(core\\.(autocrlf|eol|sparsecheckout|sparsecheckoutcone)|filter\\.)"
            ],
            layout: layout,
            limits: configLimits,
            priority: priority,
            family: .authorityMetadata,
            allowedExitCodes: [0, 1]
        )
        let resolvedExcludesFileURL = try await boundedConfigPath(
            "core.excludesFile",
            layout: layout,
            priority: priority
        )
        let resolvedAttributesFileURL = try await boundedConfigPath(
            "core.attributesFile",
            layout: layout,
            priority: priority
        )
        let resolvedExcludesFileIdentity = try resolvedExcludesFileURL.map {
            try Self.boundedAuthorityContentIdentity(at: $0)
        }
        let resolvedAttributesFileIdentity = try resolvedAttributesFileURL.map {
            try Self.boundedAuthorityContentIdentity(at: $0)
        }
        let globalIgnoreDefaults = await IgnoreRulesManager.shared.resolvedGlobalIgnoreContent()
        let globalIgnoreAuthorityIdentity = Self.sha256Hex(Data(globalIgnoreDefaults.utf8))
        let indexedTopologyIdentity = Self.sha256Hex(indexedGitlinkData)
        let prefixControlPolicyAuthorityIdentity = Self.sha256Hex(
            Data(globalIgnoreAuthorityIdentity.utf8) + Data(indexedTopologyIdentity.utf8)
        )
        #if DEBUG
            let collectedPrefixControlEvidence = try await workspaceStateAuthority
                .prefixControlEvidenceWithDetail(
                    in: layout,
                    prefix: prefix,
                    cacheMode: cacheMode,
                    policyAuthorityIdentity: prefixControlPolicyAuthorityIdentity
                ) {
                    let detailSink = PrefixControlCollectionDetailSink()
                    let footer = try await Self.streamedPrefixControlEvidenceCore(
                        layout: layout,
                        prefix: prefix,
                        candidateSource: nil,
                        resourcePolicy: .default,
                        collectionDetailSink: detailSink,
                        globalIgnoreDefaultsOverride: globalIgnoreDefaults,
                        indexedGitlinkPaths: indexedGitlinkPaths
                    )
                    return GitPrefixControlCollectedEvidence(
                        footer: footer,
                        collectionDetail: detailSink.snapshot()
                    )
                }
            let prefixControlEvidence = collectedPrefixControlEvidence.footer
            let cachedPrefixCollectionDetail = collectedPrefixControlEvidence.collectionDetail
        #else
            let prefixControlEvidence = try await workspaceStateAuthority.prefixControlEvidence(
                in: layout,
                prefix: prefix,
                cacheMode: cacheMode,
                policyAuthorityIdentity: prefixControlPolicyAuthorityIdentity
            ) {
                try await Self.streamedPrefixControlEvidence(
                    layout: layout,
                    prefix: prefix,
                    indexedGitlinkPaths: indexedGitlinkPaths,
                    globalIgnoreDefaultsOverride: globalIgnoreDefaults
                )
            }
        #endif
        let currentIndexedGitlinkData = try await indexedGitlinkAuthorityData(
            layout: layout,
            priority: priority
        )
        guard currentIndexedGitlinkData == indexedGitlinkData,
              await IgnoreRulesManager.shared.resolvedGlobalIgnoreContent() == globalIgnoreDefaults
        else {
            throw GitPrefixControlEvidenceManifestError.corrupt(
                "prefix-control authority changed during evaluation"
            )
        }
        let indexDigest = try Self.boundedAuthorityFileDigest([
            ("index", layout.gitDir.appendingPathComponent("index"))
        ], maximumBytesPerFile: 32 * 1024 * 1024)
        let repositoryIgnoreEvidence = try Self.boundedAuthorityFileEvidence([
            ("info/exclude", layout.commonDir.appendingPathComponent("info/exclude"))
        ])
        let repositoryIgnoreDigest = repositoryIgnoreEvidence.digest
        let repositoryAttributeEvidence = try Self.boundedAuthorityFileEvidence([
            ("info/attributes", layout.commonDir.appendingPathComponent("info/attributes"))
        ])
        let repositoryAttributeDigest = repositoryAttributeEvidence.digest
        let sparseEvidence = try Self.boundedAuthorityFileEvidence([
            ("sparse-checkout", layout.gitDir.appendingPathComponent("info/sparse-checkout"))
        ])
        let sparseDigest = sparseEvidence.digest
        let metadataDigest = try Self.boundedAuthorityFileDigest([
            ("dot-git", layout.dotGitPath),
            ("head", layout.gitDir.appendingPathComponent("HEAD")),
            ("packed-refs", layout.commonDir.appendingPathComponent("packed-refs")),
            ("config", layout.commonDir.appendingPathComponent("config")),
            ("config.worktree", layout.gitDir.appendingPathComponent("config.worktree"))
        ])
        let committedIgnoreControlDigest = Self.hex(prefixControlEvidence.ignoreControlDigest)
        let prefixAttributeDigest = Self.hex(prefixControlEvidence.attributeControlDigest)
        let configuredIgnoreAuthorityDigest = Self.sha256Hex(
            rootNeutralPolicyConfigData
                + Data(repositoryIgnoreDigest.utf8)
                + Self.canonicalOptionalContentIdentityData(resolvedExcludesFileIdentity)
        )
        let attributePolicyDigest = Self.sha256Hex(
            rootNeutralPolicyConfigData
                + Data(repositoryAttributeDigest.utf8)
                + Data(prefixAttributeDigest.utf8)
                + Self.canonicalOptionalContentIdentityData(resolvedAttributesFileIdentity)
        )
        let sparsePolicyDigest = Self.sha256Hex(rootNeutralPolicyConfigData + Data(sparseDigest.utf8))
        #if DEBUG
            guard let collectionDetail = cachedPrefixCollectionDetail else {
                throw GitPrefixControlEvidenceCacheError.corruptFooter
            }
            var diagnosticCompleteness: GitWorkspacePolicyCanonicalizationDiagnostics.Completeness =
                collectionDetail.collectionCompleted ? .complete : .incomplete
            let expectedRecordCount = collectionDetail.ignoreControlCount.addingReportingOverflow(
                collectionDetail.attributeControlCount
            )
            if collectionDetail.collectionCompleted,
               expectedRecordCount.overflow
               || UInt64(exactly: expectedRecordCount.partialValue) != prefixControlEvidence.recordCount
            {
                diagnosticCompleteness = .incomplete
            }
            var committedControlCount = 0
            var committedControlSummarySHA256 = Self.emptyCommittedControlSummarySHA256
            if collectionDetail.collectionCompleted {
                do {
                    let committed = try await committedControlDiagnostics(
                        treeOID: tree,
                        layout: layout,
                        priority: priority
                    )
                    committedControlCount = committed.totalCount
                    committedControlSummarySHA256 = committed.summarySHA256
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    diagnosticCompleteness = .incomplete
                }
            }
            func commonAuthorityState(
                _ value: BoundedAuthorityFileState?
            ) -> GitWorkspacePolicyCanonicalizationDiagnostics.CommonAuthorityState {
                switch value {
                case .missing: return .missing
                case .directory: return .directory
                case .regular: return .regular
                case nil:
                    diagnosticCompleteness = .incomplete
                    return .missing
                }
            }
            func externalAuthorityIdentity(
                url: URL?,
                identity: GitWorkspaceAuthorityContentIdentity?
            ) -> GitWorkspacePolicyCanonicalizationDiagnostics.ExternalAuthorityIdentity {
                let state: GitWorkspacePolicyCanonicalizationDiagnostics.ExternalAuthorityState = if url == nil {
                    .unset
                } else if identity?.exists == true {
                    .present
                } else {
                    .missing
                }
                return .init(
                    state: state,
                    identityDigest: Self.sha256Hex(Self.canonicalOptionalContentIdentityData(identity)),
                    byteCount: identity?.byteCount ?? 0
                )
            }
            let canonicalizationDiagnostics = GitWorkspacePolicyCanonicalizationDiagnostics(
                rootNeutralPolicyConfigByteCount: rootNeutralPolicyConfigData.count,
                rootNeutralPolicyConfigSHA256: Self.sha256Hex(rootNeutralPolicyConfigData),
                commonInfoExclude: .init(
                    state: commonAuthorityState(repositoryIgnoreEvidence.statesByLabel["info/exclude"]),
                    digest: repositoryIgnoreDigest
                ),
                canonicalIgnoreFooter: .init(
                    digest: committedIgnoreControlDigest,
                    recordCount: collectionDetail.ignoreControlCount
                ),
                externalExcludes: externalAuthorityIdentity(
                    url: resolvedExcludesFileURL,
                    identity: resolvedExcludesFileIdentity
                ),
                configuredIgnorePolicyDigest: configuredIgnoreAuthorityDigest,
                commonInfoAttributes: .init(
                    state: commonAuthorityState(
                        repositoryAttributeEvidence.statesByLabel["info/attributes"]
                    ),
                    digest: repositoryAttributeDigest
                ),
                canonicalAttributeFooter: .init(
                    digest: prefixAttributeDigest,
                    recordCount: collectionDetail.attributeControlCount
                ),
                externalAttributes: externalAuthorityIdentity(
                    url: resolvedAttributesFileURL,
                    identity: resolvedAttributesFileIdentity
                ),
                attributePolicyDigest: attributePolicyDigest,
                sparsePolicyDigest: sparsePolicyDigest,
                canonicalizationPolicyVersion: WorkspaceGitignorePolicyIdentity.current.rawValue,
                prunedRootCount: collectionDetail.prunedRootCount,
                prunedRootSummarySHA256: collectionDetail.prunedRootSummarySHA256,
                completeness: diagnosticCompleteness,
                committedControlCount: committedControlCount,
                committedControlSummarySHA256: committedControlSummarySHA256
            )
            let policyIdentity = GitWorkspacePolicyIdentity(
                mandatoryIgnorePolicyIdentity: WorkspaceGitignorePolicyIdentity.current.rawValue,
                committedIgnoreControlDigest: committedIgnoreControlDigest,
                configuredIgnoreAuthorityDigest: configuredIgnoreAuthorityDigest,
                attributePolicyDigest: attributePolicyDigest,
                sparsePolicyDigest: sparsePolicyDigest,
                searchABI: .current,
                resolvedExcludesFileIdentity: resolvedExcludesFileIdentity,
                resolvedAttributesFileIdentity: resolvedAttributesFileIdentity,
                canonicalizationDiagnostics: canonicalizationDiagnostics
            )
        #else
            let policyIdentity = GitWorkspacePolicyIdentity(
                mandatoryIgnorePolicyIdentity: WorkspaceGitignorePolicyIdentity.current.rawValue,
                committedIgnoreControlDigest: committedIgnoreControlDigest,
                configuredIgnoreAuthorityDigest: configuredIgnoreAuthorityDigest,
                attributePolicyDigest: attributePolicyDigest,
                sparsePolicyDigest: sparsePolicyDigest,
                searchABI: .current,
                resolvedExcludesFileIdentity: resolvedExcludesFileIdentity,
                resolvedAttributesFileIdentity: resolvedAttributesFileIdentity
            )
        #endif
        return GitWorkspaceAuthorityMetadata(
            repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: layout),
            objectFormat: format,
            headCommitOID: headCommit,
            treeOID: tree,
            repositoryRelativeRootPrefix: prefix,
            indexGeneration: indexDigest,
            checkoutConfigurationGeneration: Self.sha256Hex(configData),
            ignoreAuthorityGeneration: configuredIgnoreAuthorityDigest,
            attributeAuthorityGeneration: attributePolicyDigest,
            sparsePolicyGeneration: policyIdentity.sparsePolicyDigest,
            metadataGeneration: metadataDigest,
            policyIdentity: policyIdentity,
            resolvedExternalAuthorityPaths: [resolvedExcludesFileURL, resolvedAttributesFileURL].compactMap(\.self)
        )
    }

    func workspaceAuthoritySnapshot(
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        priority: GitProcessAdmissionPriority = .rootBootstrap,
        cacheMode: GitPrefixControlEvidenceCacheMode = .automatic
    ) async throws -> (metadata: GitWorkspaceAuthorityMetadata, snapshot: GitWorkspaceAuthoritySnapshot) {
        let metadata = try await authorityMetadata(
            in: layout,
            prefix: prefix,
            priority: priority,
            cacheMode: cacheMode
        )
        return try (metadata, makeWorkspaceAuthoritySnapshot(metadata: metadata, layout: layout))
    }

    func makeWorkspaceAuthoritySnapshot(
        metadata: GitWorkspaceAuthorityMetadata,
        layout: GitRepositoryLayout
    ) throws -> GitWorkspaceAuthoritySnapshot {
        let namespace = try GitBlobRepositoryNamespace(
            repositoryLayout: layout,
            salt: Self.workspaceAuthorityNamespaceSalt
        )
        let repositoryBindingEpoch = Self.sha256Hex(Data(
            ("workspace-authority-repository-v1\u{0}" + namespace.rawValue).utf8
        ))
        let worktreeBindingEpoch = Self.sha256Hex(Data(
            [
                "workspace-authority-worktree-v1",
                layout.gitDir.standardizedFileURL.path,
                metadata.indexGeneration,
                metadata.metadataGeneration
            ].joined(separator: "\u{0}").utf8
        ))
        let layoutGeneration = Self.sha256Hex(Data(
            [
                "workspace-authority-layout-v1",
                layout.commonDir.standardizedFileURL.path,
                layout.gitDir.standardizedFileURL.path,
                layout.workTreeRoot.standardizedFileURL.path,
                layout.isLinkedWorktree ? "linked" : "main"
            ].joined(separator: "\u{0}").utf8
        ))
        return GitWorkspaceAuthoritySnapshot(
            repositoryKey: metadata.repositoryKey,
            repositoryNamespace: namespace,
            objectFormat: metadata.objectFormat,
            headCommitOID: metadata.headCommitOID,
            treeOID: metadata.treeOID,
            repositoryRelativeRootPrefix: metadata.repositoryRelativeRootPrefix,
            repositoryBindingEpoch: repositoryBindingEpoch,
            worktreeBindingEpoch: worktreeBindingEpoch,
            layoutGeneration: layoutGeneration,
            indexGeneration: metadata.indexGeneration,
            checkoutConfigurationGeneration: metadata.checkoutConfigurationGeneration,
            metadataGeneration: metadata.metadataGeneration,
            policyIdentity: metadata.policyIdentity
        )
    }

    func boundedConfigPath(
        _ key: String,
        layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority
    ) async throws -> URL? {
        let limits = GitWorktreeInitializationLimits(
            maximumRecordCount: 1,
            maximumOutputBytes: 16 * 1024,
            commandTimeout: .seconds(5)
        )
        let data = try await runBoundedAuthorityGit(
            ["config", "--path", "-z", "--get", key],
            layout: layout,
            limits: limits,
            priority: priority,
            family: .authorityMetadata,
            allowedExitCodes: [0, 1]
        )
        guard !data.isEmpty else { return nil }
        guard data.last == 0 else {
            throw GitWorktreeInitializationError.malformedOutput("config path is not NUL terminated")
        }
        let records = data.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        guard records.count == 1,
              let value = String(data: records[0], encoding: .utf8),
              !value.isEmpty,
              !value.contains("\0")
        else {
            throw GitWorktreeInitializationError.malformedOutput("invalid config path")
        }
        let url = value.hasPrefix("/")
            ? URL(fileURLWithPath: value)
            : layout.workTreeRoot.appendingPathComponent(value)
        return url.standardizedFileURL
    }

    func boundedObjectID(
        _ specification: String,
        objectFormat: GitObjectFormat,
        layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority
    ) async throws -> GitObjectID {
        let data = try await runBoundedAuthorityGit(
            ["rev-parse", "--verify", "--end-of-options", specification],
            layout: layout,
            limits: .delta,
            priority: priority,
            family: .treeResolution
        )
        guard let value = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitWorktreeInitializationError.malformedOutput("object ID is not UTF-8")
        }
        return try GitObjectID(objectFormat: objectFormat, lowercaseHex: value)
    }

    func boundedObjectFormat(
        in layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority,
        timeout: Duration
    ) async throws -> GitObjectFormat {
        let limits = GitWorktreeInitializationLimits(
            maximumRecordCount: 1,
            maximumOutputBytes: 64,
            commandTimeout: timeout
        )
        let data = try await runBoundedAuthorityGit(
            ["rev-parse", "--show-object-format"],
            layout: layout,
            limits: limits,
            priority: priority,
            family: .treeResolution
        )
        guard let value = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitWorktreeInitializationError.malformedOutput("object format is not UTF-8")
        }
        do {
            return try GitObjectFormat(gitValue: value)
        } catch {
            throw GitWorktreeInitializationError.malformedOutput("unsupported object format")
        }
    }

    func indexedGitlinkAuthorityData(
        layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority
    ) async throws -> Data {
        try await runBoundedAuthorityGit(
            Self.targetEvidenceGitArguments(["ls-files", "--stage", "-z"]),
            layout: layout,
            limits: GitWorktreeInitializationLimits(
                maximumRecordCount: .max,
                maximumOutputBytes: 128 * 1024 * 1024,
                commandTimeout: .seconds(10)
            ),
            priority: priority,
            family: .authorityMetadata
        )
    }

    func runBoundedAuthorityGit(
        _ args: [String],
        layout: GitRepositoryLayout,
        limits: GitWorktreeInitializationLimits,
        priority: GitProcessAdmissionPriority,
        family: GitProcessCommandFamily,
        allowedExitCodes: Set<Int32> = [0]
    ) async throws -> Data {
        do {
            let (stdout, _, exitCode) = try await runGitData(
                args,
                at: layout.workTreeRoot,
                env: ["GIT_LITERAL_PATHSPECS": "1"],
                stdoutByteLimit: limits.maximumOutputBytes,
                stderrByteLimit: 64 * 1024,
                repositoryBinding: .exactWorktree(layout),
                admissionPriority: priority,
                admissionDeadline: priority == .rootBootstrap || priority == .userInitiatedAuthority
                    ? Self.gitAdmissionDeadline(after: limits.commandTimeout)
                    : nil,
                commandFamily: family,
                commandTimeout: limits.commandTimeout
            )
            guard allowedExitCodes.contains(exitCode) else {
                throw GitWorktreeInitializationError.gitFailure(exitCode: exitCode)
            }
            return stdout
        } catch GitProcessCaptureError.stdoutByteLimitExceeded,
            GitProcessCaptureError.stderrByteLimitExceeded
        {
            throw GitWorktreeInitializationError.outputLimitExceeded
        } catch GitProcessCaptureError.timedOut {
            throw GitWorktreeInitializationError.timeout
        } catch is CancellationError {
            throw CancellationError()
        }
    }

    #if DEBUG
        struct CommittedControlDiagnosticsResult {
            let totalCount: Int
            let summarySHA256: String
        }

        static let committedControlSummaryDomain = Data("rpce-committed-control-summary-v1".utf8)
        static let maximumCommittedControlTreeRecordBytes = 4 * 1024 * 1024

        /// Produces exact aggregate evidence without retaining a record array or
        /// imposing a repository-cardinality ceiling. `ls-tree` output is
        /// descriptor-bound and disk-spooled under `GitRawOutputSpoolResourcePolicy`;
        /// resident parsing is limited to one tree record plus one read chunk.
        /// Spool admission and per-record framing overflow are explicit failures,
        /// which the caller publishes as incomplete diagnostics rather than a
        /// deceptively complete truncated inventory.
        func committedControlDiagnostics(
            treeOID: GitObjectID,
            layout: GitRepositoryLayout,
            priority: GitProcessAdmissionPriority
        ) async throws -> CommittedControlDiagnosticsResult {
            let prefix = try GitRepositoryRelativeRootPrefix("")
            let inventory = try await spoolLoadedRootTreeInventory(
                treeOID,
                in: layout,
                prefix: prefix,
                priority: priority
            )
            return try Self.committedControlDiagnostics(
                from: inventory.rawOutput,
                objectFormat: treeOID.objectFormat
            )
        }

        static func committedControlDiagnostics(
            from rawOutput: GitRawOutputSpoolLease,
            objectFormat: GitObjectFormat
        ) throws -> CommittedControlDiagnosticsResult {
            let kinds: [String: GitWorkspacePrefixControlKind] = [
                ".gitignore": .gitignore,
                ".repo_ignore": .repoIgnore,
                ".cursorignore": .cursorIgnore,
                ".gitattributes": .gitAttributes
            ]
            let reader = try rawOutput.makeReader()
            var pending = Data()
            var totalCount = 0
            var digest = SHA256()
            updateLengthPrefixed(committedControlSummaryDomain, digest: &digest)

            func consume(_ rawRecord: Data) throws {
                try Task.checkCancellation()
                guard !rawRecord.isEmpty,
                      let tab = rawRecord.firstIndex(of: UInt8(ascii: "\t")),
                      let metadata = String(data: Data(rawRecord[..<tab]), encoding: .utf8),
                      let path = String(
                          data: Data(rawRecord[rawRecord.index(after: tab)...]),
                          encoding: .utf8
                      )
                else {
                    throw GitWorktreeInitializationError.malformedOutput("ls-tree diagnostics are malformed")
                }
                let fields = metadata.split(whereSeparator: \.isWhitespace)
                guard fields.count == 3 else {
                    throw GitWorktreeInitializationError.malformedOutput("ls-tree diagnostics fields are malformed")
                }
                guard fields[1] == "blob",
                      let kind = kinds[path.split(separator: "/").last.map(String.init) ?? ""]
                else { return }
                let oid = String(fields[2])
                _ = try GitObjectID(objectFormat: objectFormat, lowercaseHex: oid)
                let nextCount = totalCount.addingReportingOverflow(1)
                guard !nextCount.overflow else { throw GitWorktreeInitializationError.outputLimitExceeded }
                totalCount = nextCount.partialValue

                // Git's object ID is the authoritative content address. Hashing
                // the canonical ordered path/kind/OID tuple preserves exact
                // equivalence evidence without loading each blob or retaining it.
                updateLengthPrefixed(Data(path.utf8), digest: &digest)
                updateLengthPrefixed(Data(kind.rawValue.utf8), digest: &digest)
                updateLengthPrefixed(Data(oid.utf8), digest: &digest)
            }

            while let chunk = try reader.nextChunk() {
                var start = chunk.startIndex
                while let terminator = chunk[start...].firstIndex(of: 0) {
                    let segment = chunk[start ..< terminator]
                    let (proposedCount, overflowed) = pending.count.addingReportingOverflow(segment.count)
                    guard !overflowed, proposedCount <= maximumCommittedControlTreeRecordBytes else {
                        throw GitWorktreeInitializationError.outputLimitExceeded
                    }
                    pending.append(contentsOf: segment)
                    try consume(pending)
                    pending.removeAll(keepingCapacity: true)
                    start = chunk.index(after: terminator)
                }
                let trailing = chunk[start...]
                let (proposedCount, overflowed) = pending.count.addingReportingOverflow(trailing.count)
                guard !overflowed, proposedCount <= maximumCommittedControlTreeRecordBytes else {
                    throw GitWorktreeInitializationError.outputLimitExceeded
                }
                pending.append(contentsOf: trailing)
            }
            guard pending.isEmpty else {
                throw GitWorktreeInitializationError.malformedOutput("ls-tree diagnostics are not NUL terminated")
            }
            return CommittedControlDiagnosticsResult(
                totalCount: totalCount,
                summarySHA256: digest.finalize().map { String(format: "%02x", $0) }.joined()
            )
        }

        static func updateLengthPrefixed(_ value: Data, digest: inout SHA256) {
            var count = UInt64(value.count).bigEndian
            withUnsafeBytes(of: &count) { digest.update(bufferPointer: $0) }
            digest.update(data: value)
        }

        static var emptyCommittedControlSummarySHA256: String {
            var digest = SHA256()
            updateLengthPrefixed(committedControlSummaryDomain, digest: &digest)
            return digest.finalize().map { String(format: "%02x", $0) }.joined()
        }
    #endif
}
