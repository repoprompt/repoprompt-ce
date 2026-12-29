import CryptoKit
import Darwin
import Foundation
import OSLog
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptProcess
import RepoPromptShared

package extension GitDiffCompareSpec {
    /// Validate even programmatically constructed or decoded specs before Git runs.
    func validateRevisionArgument() throws {
        switch self {
        case let .uncommitted(base), let .uncommittedMergeBase(base),
             let .staged(base), let .stagedMergeBase(base):
            try GitRevisionArgument.validate(base)
        case let .revspec(spec):
            try GitRevisionArgument.validate(spec)
        case .unstaged:
            break
        }
    }
}

/// Async Git helper for fetching repository information
/// Based on the macOS 14+ Swift Git integration guide
package actor GitService {
    package struct UntrackedStatsKey: Hashable {
        package let root: String
        package let path: String

        package init(root: String, path: String) {
            self.root = root
            self.path = path
        }
    }

    package struct CachedUntrackedStats {
        package let fingerprint: FileContentFingerprint
        package let additions: Int?
        package let deletions: Int?
        package var lastUsed: Date
    }

    package var untrackedStatsCache: [UntrackedStatsKey: CachedUntrackedStats] = [:]
    package let untrackedStatsCacheLimit: Int
    #if DEBUG
        package var untrackedStatsReadCount = 0
        package func untrackedStatsCacheSnapshotForTesting(at root: URL) -> (reads: Int, count: Int, paths: Set<String>) {
            (untrackedStatsReadCount, untrackedStatsCache.count, Set(untrackedStatsCache.keys.filter {
                $0.root == root.standardizedFileURL.path
            }.map(\.path)))
        }
    #endif

    package func invalidateUntrackedStats(at root: URL) {
        let path = root.standardizedFileURL.path
        untrackedStatsCache = untrackedStatsCache.filter { $0.key.root != path }
    }

    package func pruneUntrackedStats(at root: URL, paths: Set<String>?) {
        let rootPath = root.standardizedFileURL.path
        let now = Date()
        untrackedStatsCache = untrackedStatsCache.filter { key, value in
            now.timeIntervalSince(value.lastUsed) < 300
                && (key.root != rootPath || paths?.contains(key.path) != false)
        }
    }

    package static let gitProcessTimeout: Duration = .seconds(120)
    package static let gitProcessTerminationGrace: Duration = .seconds(5)
    package static let gitCheckAttrOutputByteLimit = 4 * 1024 * 1024
    package static let gitBlobSizeOutputByteLimit = 64
    package static let gitBlobDiagnosticOutputByteLimit = 64 * 1024
    package static let worktreeListLogger = Logger(subsystem: "com.repoprompt.git", category: "worktree-list")
    /// Root/search startup snapshots and receipts are process-local. A process-local salt
    /// provides one path-free repository namespace shared by all GitService instances while
    /// intentionally making restart/receipt loss fall back to the full crawler.
    package static let workspaceAuthorityNamespaceSalt = Data(
        SHA256.hash(data: Data((UUID().uuidString + UUID().uuidString).utf8))
    )

    // MARK: - Worktree Layout Cache

    package struct CachedWorktreeLayout {
        package var layout: GitRepositoryLayout
        package var accessOrdinal: UInt64
        package var retainCountsByGitDirectory: [String: Int]
        package var isInvalidated: Bool

        package var retainCount: Int {
            retainCountsByGitDirectory.values.reduce(0, +)
        }
    }

    #if DEBUG
        package enum ReceiptCreationFailurePointForTesting: Equatable {
            case targetTreeUnavailable
            case witnessCoverageInvalid
            case includeCopyIncomplete
            case targetLayoutUnavailable
            case targetAuthorityUnavailable
        }

        package struct ReceiptCreationFailureForTesting {
            package let correlationID: UUID
            package let point: ReceiptCreationFailurePointForTesting
        }

        package final class ReceiptCreationFailureHook: @unchecked Sendable {
            private let lock = NSLock()
            private var failure: ReceiptCreationFailureForTesting?

            package init() {}

            package func set(correlationID: UUID, point: ReceiptCreationFailurePointForTesting?) {
                lock.lock()
                failure = point.map {
                    ReceiptCreationFailureForTesting(correlationID: correlationID, point: $0)
                }
                lock.unlock()
            }

            package func consume(
                _ point: ReceiptCreationFailurePointForTesting,
                correlationID: UUID?
            ) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard let failure,
                      failure.correlationID == correlationID,
                      failure.point == point
                else { return false }
                self.failure = nil
                return true
            }
        }

    #endif

    /// Cached Git repository layouts to avoid repeated filesystem checks.
    /// Key: standardized repo root path
    /// Value: resolved layout (only non-nil results are cached)
    package var worktreeLayoutCache: [String: CachedWorktreeLayout] = [:]
    package let worktreeLayoutCacheLimit: Int
    package var worktreeLayoutCacheAccessOrdinal: UInt64 = 0

    /// Get the repository layout for a given repo URL, using cache when available.
    /// Only caches successful resolutions to prevent unbounded cache growth from
    /// calls with non-repo paths.
    package func getLayout(for repoURL: URL) -> GitRepositoryLayout? {
        let key = repoURL.standardizedFileURL.path

        if var cached = worktreeLayoutCache[key], !cached.isInvalidated {
            worktreeLayoutCacheAccessOrdinal &+= 1
            cached.accessOrdinal = worktreeLayoutCacheAccessOrdinal
            worktreeLayoutCache[key] = cached
            return cached.layout
        }

        let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: repoURL)
        // Only cache non-nil to avoid unbounded growth from failed lookups
        if let layout {
            cacheLayout(layout, forKey: key)
        }
        return layout
    }

    package func cacheLayout(
        _ layout: GitRepositoryLayout,
        forKey key: String
    ) {
        worktreeLayoutCacheAccessOrdinal &+= 1
        let existingRetains = worktreeLayoutCache[key]?.retainCountsByGitDirectory ?? [:]
        worktreeLayoutCache[key] = CachedWorktreeLayout(
            layout: layout,
            accessOrdinal: worktreeLayoutCacheAccessOrdinal,
            retainCountsByGitDirectory: existingRetains,
            isInvalidated: false
        )
        evictWorktreeLayoutsIfNeeded()
    }

    package func evictWorktreeLayoutsIfNeeded() {
        while worktreeLayoutCache.count > worktreeLayoutCacheLimit,
              let candidate = worktreeLayoutCache
              .filter({ $0.value.retainCount == 0 })
              .min(by: { $0.value.accessOrdinal < $1.value.accessOrdinal })
        {
            worktreeLayoutCache.removeValue(forKey: candidate.key)
        }
    }

    package func retainRepositoryLayout(_ layout: GitRepositoryLayout) {
        let key = layout.workTreeRoot.standardizedFileURL.path
        let gitDirectoryKey = layout.gitDir.standardizedFileURL.path
        worktreeLayoutCacheAccessOrdinal &+= 1
        var retains = worktreeLayoutCache[key]?.retainCountsByGitDirectory ?? [:]
        retains[gitDirectoryKey, default: 0] += 1
        worktreeLayoutCache[key] = CachedWorktreeLayout(
            layout: layout,
            accessOrdinal: worktreeLayoutCacheAccessOrdinal,
            retainCountsByGitDirectory: retains,
            isInvalidated: false
        )
        evictWorktreeLayoutsIfNeeded()
    }

    package func releaseRepositoryLayout(
        workTreeRoot: URL,
        expectedGitDirectory: URL
    ) {
        let key = workTreeRoot.standardizedFileURL.path
        let gitDirectoryKey = expectedGitDirectory.standardizedFileURL.path
        guard var cached = worktreeLayoutCache[key],
              let existingCount = cached.retainCountsByGitDirectory[gitDirectoryKey],
              existingCount > 0
        else { return }
        if existingCount == 1 {
            cached.retainCountsByGitDirectory.removeValue(forKey: gitDirectoryKey)
        } else {
            cached.retainCountsByGitDirectory[gitDirectoryKey] = existingCount - 1
        }
        if cached.retainCount == 0 {
            worktreeLayoutCache.removeValue(forKey: key)
        } else {
            worktreeLayoutCache[key] = cached
        }
        evictWorktreeLayoutsIfNeeded()
    }

    package struct BlobObjectFormatCacheKey: Hashable {
        let commonDirIdentity: GitFilesystemIdentity
        let configFingerprint: GitFileStatFingerprint?
        let gitExecutablePath: String
    }

    package struct VerifiedOwnershipProbeKey: Hashable {
        let bindingKey: GitOwnershipProbeCacheKey
        let gitExecutablePath: String
        let configEnvironmentFingerprint: String
    }

    package var blobObjectFormatCache: [BlobObjectFormatCacheKey: GitObjectFormat] = [:]
    package var verifiedOwnershipProbes: [VerifiedOwnershipProbeKey: UInt64] = [:]
    package static let ownershipProbeCacheTTLNanoseconds: UInt64 = 10_000_000_000
    package static let ownershipProbeCacheLimit = 256

    package func blobObjectFormatCacheKey(for repositoryRoot: URL) -> BlobObjectFormatCacheKey? {
        guard let layout = getLayout(for: repositoryRoot) else { return nil }
        let commonPath = layout.commonDir.resolvingSymlinksInPath().standardizedFileURL.path
        guard let commonIdentity = GitFilesystemIdentity.lstat(atPath: commonPath) else {
            return nil
        }
        let configPath = layout.commonDir.appendingPathComponent("config").path
        return BlobObjectFormatCacheKey(
            commonDirIdentity: commonIdentity,
            configFingerprint: GitFileStatFingerprint.capture(atPath: configPath),
            gitExecutablePath: gitExecutableURL.path
        )
    }

    nonisolated static func ownershipConfigEnvironmentFingerprint(_ environment: [String: String]) -> String {
        let relevantKeys = [
            "HOME",
            "XDG_CONFIG_HOME",
            "GIT_CONFIG_GLOBAL",
            "GIT_CONFIG_SYSTEM",
            "GIT_CONFIG_NOSYSTEM",
            "GIT_CONFIG_COUNT",
            "GIT_CONFIG_PARAMETERS"
        ]
        var parts: [String] = []
        parts.reserveCapacity(relevantKeys.count + 8)
        for key in relevantKeys {
            if let value = environment[key] {
                parts.append("\(key)=\(value)")
            }
        }
        for key in environment.keys.filter({ $0.hasPrefix("GIT_CONFIG_KEY_") || $0.hasPrefix("GIT_CONFIG_VALUE_") }).sorted() {
            if let value = environment[key] {
                parts.append("\(key)=\(value)")
            }
        }
        var configPaths: [String] = []
        if environment["GIT_CONFIG_NOSYSTEM"] == nil {
            configPaths.append(environment["GIT_CONFIG_SYSTEM"] ?? "/etc/gitconfig")
        }
        if let globalPath = environment["GIT_CONFIG_GLOBAL"] {
            configPaths.append(globalPath)
        } else if let home = environment["HOME"], !home.isEmpty {
            configPaths.append((home as NSString).appendingPathComponent(".gitconfig"))
            let xdg = environment["XDG_CONFIG_HOME"] ?? (home as NSString).appendingPathComponent(".config")
            configPaths.append(((xdg as NSString).appendingPathComponent("git") as NSString).appendingPathComponent("config"))
        }
        for path in configPaths {
            if let fp = GitFileStatFingerprint.capture(atPath: path) {
                parts.append("f:\(path):\(fp.device):\(fp.inode):\(fp.uid):\(fp.size):\(fp.mtimeSeconds):\(fp.mtimeNanoseconds)")
            } else {
                parts.append("f:\(path):missing")
            }
        }
        return parts.joined(separator: "\u{1F}")
    }

    /// Clear the worktree layout cache (e.g., when workspace changes).
    package func clearLayoutCache() {
        blobObjectFormatCache.removeAll(keepingCapacity: false)
        verifiedOwnershipProbes.removeAll(keepingCapacity: false)
        for key in Array(worktreeLayoutCache.keys) {
            guard var cached = worktreeLayoutCache[key] else { continue }
            if cached.retainCount == 0 {
                worktreeLayoutCache.removeValue(forKey: key)
            } else {
                cached.isInvalidated = true
                worktreeLayoutCache[key] = cached
            }
        }
    }

    package let worktreeMutationCoordinator = GitWorktreeMutationCoordinator()
    package let inheritedProcessEnvironment: [String: String]
    package let gitExecutableURL: URL
    package let processAdmissionController: GitProcessAdmissionController
    package let mutationLifecycleObserver: (any GitMutationLifecycleObserver)?
    package let creationReceiptCoordinator = WorkspaceRootCreationReceiptCoordinator()
    package let processTerminationGrace: Duration
    package let processSpawner: ProcessSpawner
    package var preparedBaseProcessEnvironment: [String: String]?
    #if DEBUG
        package nonisolated let receiptCreationFailureHook = ReceiptCreationFailureHook()
        package var worktreeMutationLockAcquiredHandlerForTesting: (@Sendable (UUID?) async -> Void)?
        package var targetEvidenceDidSealBeforeCommandHandlerForTesting: (@Sendable () async throws -> Void)?
        package var drainCreationFailureForTesting: (any Error)?
        package var trackedCheckoutCloneSyscallForTesting: GitWorktreeFileCloner.CloneSyscall?
    #endif
    package static let worktreeCloneLogger = Logger(subsystem: "com.repoprompt.git", category: "worktree-clone")

    /// Spawns one git child. Injectable for deterministic launch-failure and
    /// launch-blocking tests; production always uses `ProcessLauncher`.
    package typealias ProcessSpawner = @Sendable (
        _ executablePath: String,
        _ arguments: [String],
        _ environment: [String: String],
        _ workingDirectoryPath: String
    ) throws -> SpawnedProcess

    package static let defaultProcessSpawner: ProcessSpawner = { executablePath, arguments, environment, workingDirectoryPath in
        try ProcessLauncher.spawn(
            command: executablePath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectoryPath,
            purpose: .tool
        )
    }

    package init(
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        processAdmissionController: GitProcessAdmissionController = .shared,
        mutationLifecycleObserver: (any GitMutationLifecycleObserver)? = nil,
        processTerminationGrace: Duration = GitService.gitProcessTerminationGrace,
        processSpawner: @escaping ProcessSpawner = GitService.defaultProcessSpawner,
        worktreeLayoutCacheLimit: Int = 128,
        untrackedStatsCacheLimit: Int = 4096,
        inheritedProcessEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        precondition(worktreeLayoutCacheLimit > 0)
        precondition(untrackedStatsCacheLimit >= 0)
        self.gitExecutableURL = gitExecutableURL
        self.processAdmissionController = processAdmissionController
        self.mutationLifecycleObserver = mutationLifecycleObserver
        self.processTerminationGrace = processTerminationGrace
        self.processSpawner = processSpawner
        self.worktreeLayoutCacheLimit = worktreeLayoutCacheLimit
        self.untrackedStatsCacheLimit = untrackedStatsCacheLimit
        self.inheritedProcessEnvironment = inheritedProcessEnvironment
    }

    package nonisolated func isGitProcessError(_ error: Error) -> Bool {
        error is GitError
    }

    #if DEBUG

        package func setWorktreeMutationLockAcquiredHandlerForTesting(
            _ handler: (@Sendable (UUID?) async -> Void)?
        ) {
            worktreeMutationLockAcquiredHandlerForTesting = handler
        }

        /// Replaces `fclonefileat` for tracked-checkout materialization in tests.
        package func setTrackedCheckoutCloneSyscallForTesting(_ clone: GitWorktreeFileCloner.CloneSyscall?) {
            trackedCheckoutCloneSyscallForTesting = clone
        }

        static func defaultProcessSpawnerCapturingOutputHandles(
            _ onSpawn: @escaping @Sendable (_ stdout: FileHandle, _ stderr: FileHandle) -> Void
        ) -> ProcessSpawner {
            { executablePath, arguments, environment, workingDirectoryPath in
                let spawned = try defaultProcessSpawner(executablePath, arguments, environment, workingDirectoryPath)
                onSpawn(spawned.stdout, spawned.stderr)
                return spawned
            }
        }

        /// Test-only entry to the admitted git-data path with a controllable
        /// command timeout, stdin, byte limits, and environment overlay.
        package func runGitDataForTesting(
            _ args: [String],
            at repoURL: URL,
            env: [String: String] = [:],
            stdin: Data? = nil,
            stdoutByteLimit: Int? = nil,
            stderrByteLimit: Int? = nil,
            commandTimeout: Duration = GitService.gitProcessTimeout
        ) async throws -> (Data, Data, Int32) {
            try await runGitData(
                args,
                at: repoURL,
                env: env,
                stdin: stdin,
                stdoutByteLimit: stdoutByteLimit,
                stderrByteLimit: stderrByteLimit,
                commandTimeout: commandTimeout
            )
        }

        /// Test-only entry to the spooling implementation without target-
        /// evidence parsing, so launch, timer, and process-family lifecycle
        /// contracts can be covered directly.
        package func runGitSpoolingForTesting(
            _ args: [String],
            at repoURL: URL,
            activityTimeout: Duration = .seconds(30)
        ) async throws -> (GitRawOutputSpoolLease, Data, Int32, Process.TerminationReason) {
            var environment = await processEnvironment()
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["LC_ALL"] = "C"
            environment["LANG"] = "C"
            return try await runAdmittedGitSpooling(
                args,
                at: repoURL,
                environment: environment,
                diagnosticRepositoryPath: repoURL.standardizedFileURL.path,
                processQueueWaitMicroseconds: 0,
                resourcePolicy: GitRawOutputSpoolResourcePolicy(
                    minimumFreeDiskBytes: 0,
                    activityTimeout: activityTimeout
                ),
                admissionPriority: .rootBootstrap,
                commandFamily: .repositoryRead
            )
        }

        package nonisolated func consumeReceiptCreationFailureForTesting(
            _ point: ReceiptCreationFailurePointForTesting,
            correlationID: UUID?
        ) -> Bool {
            receiptCreationFailureHook.consume(point, correlationID: correlationID)
        }
    #endif

    /// Determines which reference the working tree is compared against
    package enum CompareBase {
        /// Compare working tree against HEAD (includes staged & unstaged changes)
        case head
        /// Compare working tree/current branch against the specified branch
        case branch(String)
    }

    package struct ExecutedWorktreeCreateAddAndCopy {
        package let created: GitWorktreeDescriptor
        package let worktrees: [GitWorktreeDescriptor]
        package let includeCopyResult: GitWorktreeIncludeCopyResult?
        package let checkoutReport: GitWorktreeCheckoutReport
        package let mutationFinishedUptimeNanoseconds: UInt64
    }

    // MARK: - Public API

    /// Find the git repository root starting from the given path
    package func findGitRoot(from path: URL) async throws -> URL? {
        let (stdout, _, exitCode) = try await runGit(
            ["rev-parse", "--show-toplevel"],
            at: path,
            repositoryBinding: .discovery
        )

        guard exitCode == 0 else {
            return nil // Not a git repository or not found
        }

        let rootPath = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: rootPath)
    }

    /// Check if the given path is within a git repository
    package func isGitRepository(at path: URL) async -> Bool {
        do {
            let _ = try await findGitRoot(from: path)
            return true
        } catch {
            return false
        }
    }

    /// Distinguishes a bare repository from an ordinary non-Git directory when
    /// `--show-toplevel` cannot produce a worktree root.
    package func gitRepositoryKind(at path: URL) async throws -> GitRepositoryKind {
        if try await findGitRoot(from: path) != nil {
            return .worktree
        }
        let (stdout, _, exitCode) = try await runGit(
            ["rev-parse", "--is-bare-repository"],
            at: path,
            repositoryBinding: .discovery
        )
        guard exitCode == 0 else {
            // `rev-parse` has no repository context to inspect when this structured probe
            // exits unsuccessfully. Do not parse localized diagnostics to distinguish it.
            if Self.hasGitControlEntry(inOrAbove: path) {
                throw GitError(message: "git repository kind probe failed")
            }
            return .nonGit
        }
        switch stdout.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "true": return .bare
        case "false": return .worktree
        default:
            throw GitBlobIdentityError.malformedGitOutput("invalid bare repository response")
        }
    }

    package nonisolated static func hasGitControlEntry(inOrAbove path: URL) -> Bool {
        var directory = path.resolvingSymlinksInPath().standardizedFileURL
        for _ in 0 ..< 512 {
            var value = stat()
            let controlPath = directory.appendingPathComponent(".git").path
            if lstat(controlPath, &value) == 0 || errno == EACCES || errno == EPERM {
                return true
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { return false }
            directory = parent
        }
        return false
    }

    /// List Git worktrees for the repository using porcelain output.
    /// Prefers `--porcelain -z` and falls back to newline-delimited porcelain on older Git versions.
    package func listWorktrees(at repoURL: URL) async throws -> [GitWorktreeDescriptor] {
        let (stdout, stderr, exitCode) = try await runGit(
            ["worktree", "list", "--porcelain", "-z"],
            at: repoURL
        )

        if exitCode == 0 {
            let records = try GitWorktreePorcelainParser.parse(stdout, format: .nulTerminated)
            return try await makeWorktreeDescriptors(from: records, currentRepoURL: repoURL)
        }

        guard GitWorktreePorcelainParser.shouldFallbackFromWorktreeListZError(stderr) else {
            throw GitError(message: "git worktree list --porcelain -z failed: \(stderr)")
        }

        let (fallbackStdout, fallbackStderr, fallbackExitCode) = try await runGit(
            ["worktree", "list", "--porcelain"],
            at: repoURL
        )
        guard fallbackExitCode == 0 else {
            throw GitError(message: "git worktree list --porcelain failed: \(fallbackStderr)")
        }

        let records = try GitWorktreePorcelainParser.parse(fallbackStdout, format: .newlineTerminated)
        return try await makeWorktreeDescriptors(from: records, currentRepoURL: repoURL)
    }

    /// Create a Git worktree using the existing Git subprocess plumbing.
    package func createWorktree(
        request: GitWorktreeCreateRequest,
        at repoURL: URL
    ) async throws -> GitWorktreeDescriptor {
        let result = try await createWorktreeWithResult(request: request, at: repoURL)
        return result.descriptor
    }

    /// Create a Git worktree and return best-effort `.worktreeinclude` copy details.
    package func createWorktreeWithResult(
        request: GitWorktreeCreateRequest,
        at repoURL: URL,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> GitWorktreeCreateResult {
        let sourceLayout = getLayout(for: repoURL)
        let mutationKey = sourceLayout?.commonDir.standardizedFileURL.path
            ?? repoURL.standardizedFileURL.path
        #if DEBUG
            let mutationLockAcquiredHandler = worktreeMutationLockAcquiredHandlerForTesting
        #endif

        return try await worktreeMutationCoordinator.withLock(key: mutationKey) { [weak self] in
            guard let self else {
                throw GitError(message: "git service was released before worktree creation")
            }
            #if DEBUG
                if let mutationLockAcquiredHandler {
                    await mutationLockAcquiredHandler(nil)
                }
            #endif
            let mutationRequest = try Self.canonicalizedAppManagedRequestAtMutationBoundary(request)
            if let mainWorktreeRoot = mutationRequest.mainWorktreeRoot {
                try GitWorktreeDefaultPathPlanner.validate(
                    path: mutationRequest.path,
                    mainWorktreeRoot: mainWorktreeRoot,
                    knownWorktreeRoots: mutationRequest.knownWorktreeRoots,
                    appManagedContainer: mutationRequest.appManagedContainer,
                    allowExternalPath: mutationRequest.allowExternalPath
                )
            }
            try await validateWorktreeCreatePreconditions(mutationRequest, at: repoURL)
            let executed = try await withMutationLifecycle(at: repoURL, kind: .worktreeCreate) {
                try await self.executeWorktreeCreateAddAndCopy(
                    mutationRequest: mutationRequest,
                    at: repoURL,
                    sourceLayout: sourceLayout,
                    beforeCommit: beforeCommit
                )
            }
            return GitWorktreeCreateResult(
                descriptor: executed.created,
                includeCopyResult: executed.includeCopyResult,
                checkoutReport: executed.checkoutReport
            )
        }
    }

    /// Runs `git worktree add`, optional APFS tracked-checkout clone, layout cache invalidation,
    /// `listWorktrees`, and optional `.worktreeinclude` copying. Callers must hold the worktree
    /// mutation lock and mutation lifecycle fence.
    package func executeWorktreeCreateAddAndCopy(
        mutationRequest: GitWorktreeCreateRequest,
        at repoURL: URL,
        sourceLayout: GitRepositoryLayout?,
        beforeCommit: (@Sendable () async throws -> Void)?
    ) async throws -> ExecutedWorktreeCreateAddAndCopy {
        let eligibilityClock = ContinuousClock()
        let eligibilityStarted = eligibilityClock.now
        let trackedCloneDecision = try await trackedCheckoutCloneDecision(
            request: mutationRequest,
            sourceLayout: sourceLayout
        )
        let eligibilityMilliseconds = Self.milliseconds(eligibilityClock.now - eligibilityStarted)
        var args = ["worktree", "add"]
        if case .eligible = trackedCloneDecision { args.append("--no-checkout") }
        if mutationRequest.force { args.append("--force") }
        if mutationRequest.detach { args.append("--detach") }
        if let lockReason = mutationRequest.lockReason {
            args.append("--lock")
            if !lockReason.isEmpty {
                args.append("--reason")
                args.append(lockReason)
            }
        }
        if let branch = mutationRequest.branch, !branch.isEmpty {
            args.append("-b")
            args.append(branch)
        }
        args.append(mutationRequest.path.standardizedFileURL.path)
        if let baseRef = mutationRequest.baseRef, !baseRef.isEmpty { args.append(baseRef) }

        let (_, stderr, exitCode) = try await runGit(args, at: repoURL, beforeCommit: beforeCommit)
        guard exitCode == 0 else {
            throw Self.worktreeAddFailure(
                stderr: stderr, exitCode: exitCode, request: mutationRequest, repoURL: repoURL
            )
        }
        let checkoutReport: GitWorktreeCheckoutReport
        switch trackedCloneDecision {
        case let .ineligible(reason):
            checkoutReport = GitWorktreeCheckoutReport(
                strategy: .ordinary,
                ineligibilityReason: reason.rawValue,
                eligibilityMilliseconds: eligibilityMilliseconds
            )
        case let .eligible(plan):
            clearLayoutCache()
            checkoutReport = try await completeTrackedCheckoutClone(
                plan: plan,
                destinationURL: mutationRequest.path.standardizedFileURL
            ).withEligibilityMilliseconds(eligibilityMilliseconds)
        }
        Self.worktreeCloneLogger.debug(
            "worktree checkout strategy=\(checkoutReport.strategy.rawValue, privacy: .public) ineligible=\(checkoutReport.ineligibilityReason ?? "-", privacy: .public) files=\(checkoutReport.clonedFileCount, privacy: .public) links=\(checkoutReport.symbolicLinkCount, privacy: .public) bytes=\(checkoutReport.clonedByteCount, privacy: .public) fallback=\(checkoutReport.fallbackReason ?? "-", privacy: .private)"
        )
        let mutationFinishedUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds

        clearLayoutCache()
        let createdPath = mutationRequest.path.standardizedFileURL.path
        let worktrees = try await listWorktrees(at: repoURL)
        guard let created = worktrees.first(where: { $0.path == createdPath }) else {
            throw GitError(message: "git worktree add succeeded but created worktree was not listed: \(createdPath)")
        }
        let destinationURL = URL(fileURLWithPath: created.path, isDirectory: true)
        let includeCopyResult = try await copyWorktreeIncludeFilesIfRequested(
            request: mutationRequest,
            sourceRepoURL: repoURL,
            destinationURL: destinationURL
        )
        return ExecutedWorktreeCreateAddAndCopy(
            created: created,
            worktrees: worktrees,
            includeCopyResult: includeCopyResult,
            checkoutReport: checkoutReport,
            mutationFinishedUptimeNanoseconds: mutationFinishedUptimeNanoseconds
        )
    }
}
