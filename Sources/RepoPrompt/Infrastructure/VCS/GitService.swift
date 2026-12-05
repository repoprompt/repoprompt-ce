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

extension GitDiffCompareSpec {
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

protocol GitPrefixControlCandidateSource: AnyObject {
    func nextCandidate() throws -> URL?
    func skipDescendants()
    var currentCandidateKind: GitPrefixControlCandidateKind { get }
}

enum GitPrefixControlCandidateKind {
    case directory
    case regularFile
    case symbolicLink
    case other
}

extension GitPrefixControlCandidateSource {
    var currentCandidateKind: GitPrefixControlCandidateKind {
        .other
    }
}

/// Async Git helper for fetching repository information
/// Based on the macOS 14+ Swift Git integration guide
actor GitService: WorkspaceGitClient {
    struct UntrackedStatsKey: Hashable {
        let root: String
        let path: String
    }

    struct CachedUntrackedStats {
        let fingerprint: FileContentFingerprint
        let additions: Int?
        let deletions: Int?
        var lastUsed: Date
    }

    var untrackedStatsCache: [UntrackedStatsKey: CachedUntrackedStats] = [:]
    let untrackedStatsCacheLimit: Int
    #if DEBUG
        var untrackedStatsReadCount = 0
        func untrackedStatsCacheSnapshotForTesting(at root: URL) -> (reads: Int, count: Int, paths: Set<String>) {
            (untrackedStatsReadCount, untrackedStatsCache.count, Set(untrackedStatsCache.keys.filter {
                $0.root == root.standardizedFileURL.path
            }.map(\.path)))
        }
    #endif

    func invalidateUntrackedStats(at root: URL) {
        let path = root.standardizedFileURL.path
        untrackedStatsCache = untrackedStatsCache.filter { $0.key.root != path }
    }

    func pruneUntrackedStats(at root: URL, paths: Set<String>?) {
        let rootPath = root.standardizedFileURL.path
        let now = Date()
        untrackedStatsCache = untrackedStatsCache.filter { key, value in
            now.timeIntervalSince(value.lastUsed) < 300
                && (key.root != rootPath || paths?.contains(key.path) != false)
        }
    }

    static let gitProcessTimeout: Duration = .seconds(120)
    static let gitProcessTerminationGrace: Duration = .seconds(5)
    static let gitCheckAttrOutputByteLimit = 4 * 1024 * 1024
    static let gitBlobSizeOutputByteLimit = 64
    static let gitBlobDiagnosticOutputByteLimit = 64 * 1024
    static let worktreeListLogger = Logger(subsystem: "com.repoprompt.git", category: "worktree-list")
    /// Root/search startup snapshots and receipts are process-local. A process-local salt
    /// provides one path-free repository namespace shared by all GitService instances while
    /// intentionally making restart/receipt loss fall back to the full crawler.
    static let workspaceAuthorityNamespaceSalt = Data(
        SHA256.hash(data: Data((UUID().uuidString + UUID().uuidString).utf8))
    )

    // MARK: - Types

    struct GitError: LocalizedError {
        let message: String
        /// Set only by worktree creation, where the evidence is: its preflight or Git's own `worktree add` stderr.
        /// Callers classify from this, never by searching a message that also carries refs and paths.
        var worktreeCreateFailure: WorktreeCreateFailure?
        var errorDescription: String? {
            GitService.friendlyErrorDescription(for: message)
        }

        /// The same failure, also naming the workspace root that `checkout` serves.
        func naming(workspaceRoot: String, servedBy checkout: String) -> GitError {
            GitError(
                message: "\(message) Workspace root \(workspaceRoot) is served by checkout \(checkout).",
                worktreeCreateFailure: worktreeCreateFailure
            )
        }
    }

    struct WorktreeCreateFailure: Equatable {
        /// Refused under the mutation lock before any creation side effect or commit fence: nothing was created.
        let refusedBeforeCreation: Bool
        /// The requested branch already exists, by the preflight check or by Git's own report.
        let branchExists: Bool
    }

    struct ResolvedWorktreeRecord: Equatable {
        let record: GitWorktreePorcelainRecord
        let pathURL: URL
        let layout: GitRepositoryLayout?
    }

    struct WorktreeAliasResolution: Equatable {
        let records: [ResolvedWorktreeRecord]
        let collapsedAliasCount: Int
    }

    enum WorktreeAliasConflict: String, Error, Equatable {
        case recordMetadata = "record_metadata"
        case repositoryLayout = "repository_layout"
    }

    enum GitProcessCaptureError: Error, Equatable {
        case stdoutByteLimitExceeded
        case stderrByteLimitExceeded
        case timedOut
    }

    enum GitProcessRepositoryBinding {
        /// Deliberate app discovery only; MCP root grants use scoped layout resolution.
        case discovery
        case inferred
        case exactObjectRead(GitRepositoryLayout)
        case exactWorktree(GitRepositoryLayout)
    }

    // MARK: - Worktree Layout Cache

    struct CachedWorktreeLayout {
        var layout: GitRepositoryLayout
        var accessOrdinal: UInt64
        var retainCountsByGitDirectory: [String: Int]
        var isInvalidated: Bool

        var retainCount: Int {
            retainCountsByGitDirectory.values.reduce(0, +)
        }
    }

    #if DEBUG
        enum ReceiptCreationFailurePointForTesting: Equatable {
            case targetTreeUnavailable
            case witnessCoverageInvalid
            case includeCopyIncomplete
            case targetLayoutUnavailable
            case targetAuthorityUnavailable
        }

        struct ReceiptCreationFailureForTesting {
            let correlationID: UUID
            let point: ReceiptCreationFailurePointForTesting
        }

        final class ReceiptCreationFailureHook: @unchecked Sendable {
            private let lock = NSLock()
            private var failure: ReceiptCreationFailureForTesting?

            func set(correlationID: UUID, point: ReceiptCreationFailurePointForTesting?) {
                lock.lock()
                failure = point.map {
                    ReceiptCreationFailureForTesting(correlationID: correlationID, point: $0)
                }
                lock.unlock()
            }

            func consume(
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

        final class ReceiptCreationTerminalClaim: @unchecked Sendable {
            private let lock = NSLock()
            private var claimed = false

            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !claimed else { return false }
                claimed = true
                return true
            }
        }

        final class ReceiptParentLookupTrace: @unchecked Sendable {
            var currentLeasePresent: Bool?
            var currentLeaseCurrentAtSnapshotLookup: Bool?
            var currentSnapshotPresent: Bool?
            var currentSnapshotContentAddressValid: Bool?
            var currentSnapshotSHA256: String?
            var route: WorktreeStartupInstrumentation.ReceiptParentLookupRoute = .notAttempted
            var failure: WorktreeStartupInstrumentation.ReceiptParentLookupFailure = .none
        }

        @TaskLocal static var currentReceiptParentLookupTrace: ReceiptParentLookupTrace?

        struct WorktreeLayoutCacheSnapshot: Equatable {
            let entryCount: Int
            let retainedPaths: Set<String>
            let invalidatedPaths: Set<String>
            let paths: Set<String>
        }
    #endif

    /// Cached Git repository layouts to avoid repeated filesystem checks.
    /// Key: standardized repo root path
    /// Value: resolved layout (only non-nil results are cached)
    var worktreeLayoutCache: [String: CachedWorktreeLayout] = [:]
    let worktreeLayoutCacheLimit: Int
    var worktreeLayoutCacheAccessOrdinal: UInt64 = 0

    /// Get the repository layout for a given repo URL, using cache when available.
    /// Only caches successful resolutions to prevent unbounded cache growth from
    /// calls with non-repo paths.
    func getLayout(for repoURL: URL) -> GitRepositoryLayout? {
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

    func cacheLayout(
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

    func evictWorktreeLayoutsIfNeeded() {
        while worktreeLayoutCache.count > worktreeLayoutCacheLimit,
              let candidate = worktreeLayoutCache
              .filter({ $0.value.retainCount == 0 })
              .min(by: { $0.value.accessOrdinal < $1.value.accessOrdinal })
        {
            worktreeLayoutCache.removeValue(forKey: candidate.key)
        }
    }

    func retainRepositoryLayout(_ layout: GitRepositoryLayout) {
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

    func releaseRepositoryLayout(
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

    /// Clear the worktree layout cache (e.g., when workspace changes).
    func clearLayoutCache() {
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

    #if DEBUG
        func worktreeLayoutCacheSnapshotForTesting() -> WorktreeLayoutCacheSnapshot {
            WorktreeLayoutCacheSnapshot(
                entryCount: worktreeLayoutCache.count,
                retainedPaths: Set(worktreeLayoutCache.compactMap { key, value in
                    value.retainCount > 0 ? key : nil
                }),
                invalidatedPaths: Set(worktreeLayoutCache.compactMap { key, value in
                    value.isInvalidated ? key : nil
                }),
                paths: Set(worktreeLayoutCache.keys)
            )
        }
    #endif

    let worktreeMutationCoordinator = GitWorktreeMutationCoordinator()
    let inheritedProcessEnvironment: [String: String]
    let gitExecutableURL: URL
    let processAdmissionController: GitProcessAdmissionController
    let workspaceStateAuthority: GitWorkspaceStateAuthority
    let creationReceiptCoordinator = WorkspaceRootCreationReceiptCoordinator()
    let processTerminationGrace: Duration
    let processSpawner: ProcessSpawner
    var preparedBaseProcessEnvironment: [String: String]?
    #if DEBUG
        nonisolated let receiptCreationFailureHook = ReceiptCreationFailureHook()
        var worktreeMutationLockAcquiredHandlerForTesting: (@Sendable (UUID?) async -> Void)?
        var targetEvidenceDidSealBeforeCommandHandlerForTesting: (@Sendable () async throws -> Void)?
        var drainCreationFailureForTesting: (any Error)?
        var trackedCheckoutCloneSyscallForTesting: GitWorktreeFileCloner.CloneSyscall?
    #endif
    static let worktreeCloneLogger = Logger(subsystem: "com.repoprompt.git", category: "worktree-clone")

    /// Spawns one git child. Injectable for deterministic launch-failure and
    /// launch-blocking tests; production always uses `ProcessLauncher`.
    typealias ProcessSpawner = @Sendable (
        _ executablePath: String,
        _ arguments: [String],
        _ environment: [String: String],
        _ workingDirectoryPath: String
    ) throws -> SpawnedProcess

    static let defaultProcessSpawner: ProcessSpawner = { executablePath, arguments, environment, workingDirectoryPath in
        try ProcessLauncher.spawn(
            command: executablePath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectoryPath,
            purpose: .tool
        )
    }

    init(
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        processAdmissionController: GitProcessAdmissionController = .shared,
        workspaceStateAuthority: GitWorkspaceStateAuthority = .shared,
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
        self.workspaceStateAuthority = workspaceStateAuthority
        self.processTerminationGrace = processTerminationGrace
        self.processSpawner = processSpawner
        self.worktreeLayoutCacheLimit = worktreeLayoutCacheLimit
        self.untrackedStatsCacheLimit = untrackedStatsCacheLimit
        self.inheritedProcessEnvironment = inheritedProcessEnvironment
    }

    #if DEBUG
        func setReceiptCreationFailureForTesting(
            correlationID: UUID,
            point: ReceiptCreationFailurePointForTesting?
        ) {
            receiptCreationFailureHook.set(correlationID: correlationID, point: point)
        }

        func setWorktreeMutationLockAcquiredHandlerForTesting(
            _ handler: (@Sendable (UUID?) async -> Void)?
        ) {
            worktreeMutationLockAcquiredHandlerForTesting = handler
        }

        /// Replaces `fclonefileat` for tracked-checkout materialization in tests.
        func setTrackedCheckoutCloneSyscallForTesting(_ clone: GitWorktreeFileCloner.CloneSyscall?) {
            trackedCheckoutCloneSyscallForTesting = clone
        }

        func setTargetEvidenceDidSealBeforeCommandHandlerForTesting(
            _ handler: (@Sendable () async throws -> Void)?
        ) {
            targetEvidenceDidSealBeforeCommandHandlerForTesting = handler
        }

        /// Test-only injection of a pipe-drain construction failure after a
        /// successful spawn, to exercise the reap-before-completion invariant.
        func setDrainCreationFailureForTesting(_ error: (any Error)?) {
            drainCreationFailureForTesting = error
        }

        /// Test-only entry to the admitted git-data path with a controllable
        /// command timeout, stdin, byte limits, and environment overlay.
        func runGitDataForTesting(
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
        func runGitSpoolingForTesting(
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

        func waitForWorktreeMutationWaiterForTesting(at repoURL: URL) async {
            let mutationKey = getLayout(for: repoURL)?.commonDir.standardizedFileURL.path
                ?? repoURL.standardizedFileURL.path
            await worktreeMutationCoordinator.waitForQueuedWaiterForTesting(key: mutationKey)
        }

        nonisolated func consumeReceiptCreationFailureForTesting(
            _ point: ReceiptCreationFailurePointForTesting,
            correlationID: UUID?
        ) -> Bool {
            receiptCreationFailureHook.consume(point, correlationID: correlationID)
        }

        nonisolated static func receiptMatch(
            _ matches: Bool
        ) -> WorktreeStartupInstrumentation.ReceiptMatchState {
            matches ? .match : .mismatch
        }

        nonisolated static func receiptAuthorityKeyDigest(
            _ key: GitWorkspaceAuthorityRepositoryKey
        ) -> String {
            WorktreeStartupInstrumentation.receiptDecisionDigest(
                [
                    key.standardizedCommonDirectoryPath,
                    key.standardizedGitDirectoryPath,
                    key.commonDirectoryDevice.map(String.init) ?? "missing-device",
                    key.commonDirectoryInode.map(String.init) ?? "missing-inode"
                ].joined(separator: "\0"),
                domain: .authorityKey
            )
        }

        nonisolated static func applyReceiptWitnessCoverage(
            _ coverage: GitWorktreeCreationWitnessCoverage?,
            to decision: inout WorktreeStartupInstrumentation.ReceiptCreationDecision
        ) {
            decision.witnessFinished = coverage != nil
            guard let coverage else { return }
            decision.witnessStartEventID = coverage.startEventID
            decision.witnessEndEventID = coverage.endEventID
            decision.witnessStartEventIDValid = coverage.startEventID > 0
                && coverage.startEventID != UInt64.max
            decision.witnessEndEventIDValid = coverage.endEventID > 0
                && coverage.endEventID != UInt64.max
            decision.witnessStableRootAvailableBeforeMutation = coverage.stableWatchRootAvailableBeforeMutation
            decision.witnessDestinationAbsentBeforeMutation = coverage.destinationWasAbsentBeforeMutation
            decision.witnessDestinationStrictDescendant = coverage.destinationWasStrictDescendant
            decision.witnessStableRootUnchangedAfterInitialization =
                coverage.stableWatchRootUnchangedAfterInitialization
            decision.witnessStreamCreationSucceeded = coverage.streamCreationSucceeded
            decision.witnessActivationFlushCompleted = coverage.activationFlushCompleted
            decision.witnessActivationCallbackBarrierCompleted = coverage.activationCallbackBarrierCompleted
            decision.witnessEndingFlushCompleted = coverage.endingFlushCompleted
            decision.witnessEndingCallbackBarrierCompleted = coverage.endingCallbackBarrierCompleted
            decision.witnessStartAcceptedCallbackWatermark = coverage.startAcceptedCallbackWatermark
            decision.witnessEndAcceptedCallbackWatermark = coverage.endAcceptedCallbackWatermark
            decision.witnessAcceptedCallbackCount = coverage.acceptedCallbackCount
            decision.witnessAcceptedEventCount = coverage.acceptedEventCount
            decision.witnessAcceptedDestinationEventCount = coverage.acceptedDestinationEventCount
            decision.witnessAcceptedNonDestinationEventCount = coverage.acceptedNonDestinationEventCount
            decision.witnessMustScanSubDirs = coverage.mustScanSubDirs
            decision.witnessRootChanged = coverage.rootChanged
            decision.witnessUserDropped = coverage.userDropped
            decision.witnessKernelDropped = coverage.kernelDropped
            decision.witnessEventIDsWrapped = coverage.eventIDsWrapped
            decision.witnessEventIDRegressed = coverage.eventIDRegressed
            decision.witnessLifetimeExceeded = coverage.lifetimeExceeded
            decision.witnessGap = coverage.hadGap
            decision.witnessDrop = coverage.hadDrop
            decision.witnessOverflow = coverage.overflowed
            decision.witnessProvesInterval = coverage.provesCreationInterval
        }
    #endif

    struct UncommittedFile: Equatable {
        let path: String
        let status: String // M, A, D, R, C, U, ?, !
        let additions: Int?
        let deletions: Int?

        init(
            path: String,
            status: String,
            additions: Int? = nil,
            deletions: Int? = nil
        ) {
            self.path = path
            self.status = status
            self.additions = additions
            self.deletions = deletions
        }
    }

    struct Branch {
        let name: String
        let isCurrent: Bool
        let lastCommitDate: Date?
    }

    struct Tag {
        let name: String
        let commitDate: Date?
    }

    /// Determines which reference the working tree is compared against
    enum CompareBase {
        /// Compare working tree against HEAD (includes staged & unstaged changes)
        case head
        /// Compare working tree/current branch against the specified branch
        case branch(String)
    }

    // MARK: - Public API

    /// Find the git repository root starting from the given path
    func findGitRoot(from path: URL) async throws -> URL? {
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
    func isGitRepository(at path: URL) async -> Bool {
        do {
            let _ = try await findGitRoot(from: path)
            return true
        } catch {
            return false
        }
    }

    /// Distinguishes a bare repository from an ordinary non-Git directory when
    /// `--show-toplevel` cannot produce a worktree root.
    func gitRepositoryKind(at path: URL) async throws -> GitRepositoryKind {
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

    nonisolated static func hasGitControlEntry(inOrAbove path: URL) -> Bool {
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
    func listWorktrees(at repoURL: URL) async throws -> [GitWorktreeDescriptor] {
        let (stdout, stderr, exitCode) = try await runGit(
            ["worktree", "list", "--porcelain", "-z"],
            at: repoURL
        )

        if exitCode == 0 {
            let records = try GitWorktreePorcelainParser.parse(stdout, format: .nulTerminated)
            return try await makeWorktreeDescriptors(from: records, currentRepoURL: repoURL)
        }

        guard Self.shouldFallbackFromWorktreeListZError(stderr) else {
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
    func createWorktree(
        request: GitWorktreeCreateRequest,
        at repoURL: URL
    ) async throws -> GitWorktreeDescriptor {
        let result = try await createWorktreeWithResult(request: request, at: repoURL)
        return result.descriptor
    }

    /// Create a Git worktree and return best-effort `.worktreeinclude` copy details.
    /// Receipt observation is additive and fail-open: creation remains successful when
    /// authority or witness evidence cannot be proven.
    func createWorktreeWithResult(
        request: GitWorktreeCreateRequest,
        at repoURL: URL,
        initializationContext: GitWorktreeInitializationContext? = nil,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> GitWorktreeCreateResult {
        let sourceLayout = getLayout(for: repoURL)
        let mutationKey = sourceLayout?.commonDir.standardizedFileURL.path
            ?? repoURL.standardizedFileURL.path
        let destinationIsAppManaged = request.appManagedContainer.map {
            Self.isPath(request.path, equalToOrInside: $0)
        } ?? false
        let reusableReceiptDestinationIsEligible = destinationIsAppManaged
            && request.copyWorktreeIncludeFiles
        #if DEBUG
            let initialReceiptDecision = initializationContext.map { context in
                var decision = WorktreeStartupInstrumentation.ReceiptCreationDecision()
                decision.sourceLayoutState = if let sourceLayout {
                    sourceLayout.isLinkedWorktree ? .linkedWorktree : .mainCheckout
                } else {
                    .missing
                }
                decision.destinationEligibility = if !destinationIsAppManaged {
                    .notAppManaged
                } else if !request.copyWorktreeIncludeFiles {
                    .includeCopyDisabled
                } else {
                    .eligible
                }
                decision.requestedPrefixDigest = WorktreeStartupInstrumentation.receiptDecisionDigest(
                    context.repositoryRelativeRootPrefix.value,
                    domain: .requestedPrefix
                )
                decision.includeCopyRequested = request.copyWorktreeIncludeFiles
                decision.witnessRequested = false
                decision.witnessStarted = false
                if let sourceLayout {
                    decision.sourceAuthorityKeyDigest = Self.receiptAuthorityKeyDigest(
                        GitWorkspaceAuthorityRepositoryKey(layout: sourceLayout)
                    )
                    decision.sourceCommonDirectoryDigest = WorktreeStartupInstrumentation.receiptDecisionDigest(
                        sourceLayout.commonDir.standardizedFileURL.path,
                        domain: .commonDirectory
                    )
                }
                return decision
            }
            let receiptCreationTerminalClaim = initializationContext.map { _ in
                ReceiptCreationTerminalClaim()
            }
            let mutationLockAcquiredHandler = worktreeMutationLockAcquiredHandlerForTesting
        #endif

        do {
            return try await worktreeMutationCoordinator.withLock(key: mutationKey) { [weak self] in
                guard let self else {
                    throw GitError(message: "git service was released before worktree creation")
                }
                #if DEBUG
                    if let mutationLockAcquiredHandler {
                        await mutationLockAcquiredHandler(initializationContext?.correlationID)
                    }
                #endif
                let mutationRequest = try Self.canonicalizedAppManagedRequestAtMutationBoundary(request)
                #if DEBUG
                    let parentLookupTrace = initializationContext.map { _ in ReceiptParentLookupTrace() }
                    var receiptDecision = initialReceiptDecision
                #endif
                if let mainWorktreeRoot = mutationRequest.mainWorktreeRoot {
                    do {
                        try GitWorktreeDefaultPathPlanner.validate(
                            path: mutationRequest.path,
                            mainWorktreeRoot: mainWorktreeRoot,
                            knownWorktreeRoots: mutationRequest.knownWorktreeRoots,
                            appManagedContainer: mutationRequest.appManagedContainer,
                            allowExternalPath: mutationRequest.allowExternalPath
                        )
                    } catch {
                        #if DEBUG
                            if let initializationContext,
                               var receiptDecision,
                               receiptCreationTerminalClaim?.claim() == true
                            {
                                receiptDecision.outcome = .failed
                                WorktreeStartupInstrumentation.recordReceiptCreationDecision(
                                    correlationID: initializationContext.correlationID,
                                    decision: receiptDecision,
                                    terminal: true
                                )
                            }
                        #endif
                        throw error
                    }
                }
                // Deterministic Git refusals settle here, before any creation side effect and
                // before the caller's commit fence, so a protected caller can report not-applied.
                try await validateWorktreeCreatePreconditions(mutationRequest, at: repoURL)
                var parentEvidence: (
                    lease: GitWorkspaceAuthorityLease,
                    snapshot: WorkspaceRootReusableSnapshot,
                    baseTree: GitObjectID
                )?
                var witnessSession: WorkspaceRootCreationReceiptCoordinator.Session?
                var reusableEvidence: (
                    lease: GitWorkspaceAuthorityLease,
                    snapshot: WorkspaceRootReusableSnapshot
                )?
                if let initializationContext,
                   initializationContext.observeReceipt,
                   reusableReceiptDestinationIsEligible,
                   let sourceLayout
                {
                    #if DEBUG
                        reusableEvidence = try? await Self.$currentReceiptParentLookupTrace.withValue(
                            parentLookupTrace
                        ) {
                            try await self.reusableParentEvidence(
                                layout: sourceLayout,
                                prefix: initializationContext.repositoryRelativeRootPrefix
                            )
                        }
                    #else
                        reusableEvidence = try? await reusableParentEvidence(
                            layout: sourceLayout,
                            prefix: initializationContext.repositoryRelativeRootPrefix
                        )
                    #endif
                }
                if let initializationContext,
                   let sourceLayout,
                   let reusableEvidence
                {
                    #if DEBUG
                        receiptDecision?.currentLeasePresent = parentLookupTrace?.currentLeasePresent
                        receiptDecision?.currentLeaseCurrentAtSnapshotLookup = parentLookupTrace?
                            .currentLeaseCurrentAtSnapshotLookup
                        receiptDecision?.currentSnapshotPresent = parentLookupTrace?.currentSnapshotPresent
                        receiptDecision?.currentSnapshotContentAddressValid = parentLookupTrace?
                            .currentSnapshotContentAddressValid
                        receiptDecision?.currentSnapshotSHA256 = parentLookupTrace?.currentSnapshotSHA256
                        receiptDecision?.parentLookupRoute = parentLookupTrace?.route ?? .notAttempted
                        receiptDecision?.parentLookupFailure = parentLookupTrace?.failure ?? .none
                        receiptDecision?.parentAuthorityKeyMatch = Self.receiptMatch(
                            reusableEvidence.lease.snapshot.repositoryKey
                                == GitWorkspaceAuthorityRepositoryKey(layout: sourceLayout)
                        )
                        receiptDecision?.parentPrefixMatch = Self.receiptMatch(
                            reusableEvidence.lease.snapshot.repositoryRelativeRootPrefix
                                == initializationContext.repositoryRelativeRootPrefix
                        )
                        receiptDecision?.repositoryNamespaceDigest = WorktreeStartupInstrumentation
                            .receiptDecisionDigest(
                                reusableEvidence.lease.snapshot.repositoryNamespace.rawValue,
                                domain: .repositoryNamespace
                            )
                    #endif
                    var targetTree = try? await resolveTreeOID(
                        mutationRequest.baseRef?.isEmpty == false ? mutationRequest.baseRef! : "HEAD",
                        in: sourceLayout
                    )
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .targetTreeUnavailable,
                            correlationID: initializationContext.correlationID
                        ) {
                            targetTree = nil
                        }
                    #endif
                    if let targetTree {
                        #if DEBUG
                            receiptDecision?.targetTreeResolution = .succeeded
                            receiptDecision?.witnessRequested = true
                        #endif
                        parentEvidence = (reusableEvidence.lease, reusableEvidence.snapshot, targetTree)
                        if let stableWatchRootURL = mutationRequest.appManagedContainer {
                            witnessSession = await creationReceiptCoordinator.start(
                                destinationURL: mutationRequest.path,
                                stableWatchRootURL: stableWatchRootURL
                            )
                        }
                        #if DEBUG
                            receiptDecision?.witnessStarted = witnessSession?.streamStartedBeforeMutation ?? false
                        #endif
                    } else {
                        #if DEBUG
                            receiptDecision?.targetTreeResolution = .failed
                        #endif
                    }
                }
                #if DEBUG
                    if parentEvidence == nil {
                        receiptDecision?.currentLeasePresent = parentLookupTrace?.currentLeasePresent
                        receiptDecision?.currentLeaseCurrentAtSnapshotLookup = parentLookupTrace?
                            .currentLeaseCurrentAtSnapshotLookup
                        receiptDecision?.currentSnapshotPresent = parentLookupTrace?.currentSnapshotPresent
                        receiptDecision?.currentSnapshotContentAddressValid = parentLookupTrace?
                            .currentSnapshotContentAddressValid
                        receiptDecision?.currentSnapshotSHA256 = parentLookupTrace?.currentSnapshotSHA256
                        receiptDecision?.parentLookupRoute = parentLookupTrace?.route ?? .notAttempted
                        receiptDecision?.parentLookupFailure = parentLookupTrace?.failure ?? .none
                    }
                #endif

                let mutationToken: GitWorkspaceMutationToken? = if let sourceLayout {
                    await workspaceStateAuthority.beginMutation(
                        repositoryKey: GitWorkspaceAuthorityRepositoryKey(layout: sourceLayout),
                        kind: .worktreeCreate,
                        correlationID: initializationContext?.correlationID
                    )
                } else {
                    nil
                }
                do {
                    #if DEBUG
                        let benchmarkMutationStarted = DispatchTime.now().uptimeNanoseconds
                    #endif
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
                        await clearLayoutCache()
                        checkoutReport = try await completeTrackedCheckoutClone(
                            plan: plan,
                            destinationURL: mutationRequest.path.standardizedFileURL
                        ).withEligibilityMilliseconds(eligibilityMilliseconds)
                    }
                    Self.worktreeCloneLogger.debug(
                        "worktree checkout strategy=\(checkoutReport.strategy.rawValue, privacy: .public) ineligible=\(checkoutReport.ineligibilityReason ?? "-", privacy: .public) files=\(checkoutReport.clonedFileCount, privacy: .public) links=\(checkoutReport.symbolicLinkCount, privacy: .public) bytes=\(checkoutReport.clonedByteCount, privacy: .public) fallback=\(checkoutReport.fallbackReason ?? "-", privacy: .private)"
                    )
                    #if DEBUG
                        let benchmarkMutationFinished = DispatchTime.now().uptimeNanoseconds
                        let benchmarkPostMutationStarted = benchmarkMutationFinished
                    #endif

                    await clearLayoutCache()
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

                    var targetLayout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: destinationURL)
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .targetLayoutUnavailable,
                            correlationID: initializationContext?.correlationID
                        ) {
                            targetLayout = nil
                        }
                    #endif
                    var witnessCoverage: GitWorktreeCreationWitnessCoverage?
                    if let activeWitnessSession = witnessSession {
                        witnessCoverage = await creationReceiptCoordinator.finish(activeWitnessSession)
                    }
                    witnessSession = nil
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .witnessCoverageInvalid,
                            correlationID: initializationContext?.correlationID
                        ), let coverage = witnessCoverage {
                            witnessCoverage = GitWorktreeCreationWitnessCoverage(
                                startedAtUptimeNanoseconds: coverage.startedAtUptimeNanoseconds,
                                endedAtUptimeNanoseconds: coverage.endedAtUptimeNanoseconds,
                                startEventID: coverage.startEventID,
                                endEventID: coverage.endEventID,
                                stableWatchRootAvailableBeforeMutation: coverage
                                    .stableWatchRootAvailableBeforeMutation,
                                destinationWasAbsentBeforeMutation: coverage.destinationWasAbsentBeforeMutation,
                                destinationWasStrictDescendant: coverage.destinationWasStrictDescendant,
                                stableWatchRootUnchangedAfterInitialization: coverage
                                    .stableWatchRootUnchangedAfterInitialization,
                                streamCreationSucceeded: coverage.streamCreationSucceeded,
                                streamStartedBeforeMutation: coverage.streamStartedBeforeMutation,
                                activationFlushCompleted: coverage.activationFlushCompleted,
                                activationCallbackBarrierCompleted: coverage
                                    .activationCallbackBarrierCompleted,
                                streamEndedAfterInitialization: coverage.streamEndedAfterInitialization,
                                endingFlushCompleted: coverage.endingFlushCompleted,
                                endingCallbackBarrierCompleted: coverage.endingCallbackBarrierCompleted,
                                startAcceptedCallbackWatermark: coverage.startAcceptedCallbackWatermark,
                                endAcceptedCallbackWatermark: coverage.endAcceptedCallbackWatermark,
                                acceptedCallbackCount: coverage.acceptedCallbackCount,
                                acceptedEventCount: coverage.acceptedEventCount,
                                acceptedDestinationEventCount: coverage.acceptedDestinationEventCount,
                                acceptedNonDestinationEventCount: coverage.acceptedNonDestinationEventCount,
                                mustScanSubDirs: coverage.mustScanSubDirs,
                                rootChanged: coverage.rootChanged,
                                userDropped: coverage.userDropped,
                                kernelDropped: coverage.kernelDropped,
                                eventIDsWrapped: coverage.eventIDsWrapped,
                                eventIDRegressed: coverage.eventIDRegressed,
                                lifetimeExceeded: coverage.lifetimeExceeded,
                                hadGap: true,
                                hadDrop: coverage.hadDrop,
                                overflowed: coverage.overflowed
                            )
                        }
                        if var decision = receiptDecision {
                            Self.applyReceiptWitnessCoverage(witnessCoverage, to: &decision)
                            receiptDecision = decision
                        }
                    #endif
                    if let mutationToken {
                        await workspaceStateAuthority.finishMutation(mutationToken, outcome: .succeeded)
                    }
                    #if DEBUG
                        let targetAuthorityWasAttempted = targetLayout != nil
                            && initializationContext != nil
                            && parentEvidence != nil
                    #endif
                    var targetAuthority: GitWorkspaceAuthoritySnapshot? = if let targetLayout,
                                                                             let initializationContext,
                                                                             parentEvidence != nil
                    {
                        try? await generationFencedAuthoritySnapshot(
                            layout: targetLayout,
                            prefix: initializationContext.repositoryRelativeRootPrefix
                        )
                    } else {
                        nil
                    }
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .targetAuthorityUnavailable,
                            correlationID: initializationContext?.correlationID
                        ) {
                            targetAuthority = nil
                        }
                        receiptDecision?.targetAuthorityCapture = if targetAuthorityWasAttempted {
                            targetAuthority == nil ? .failed : .succeeded
                        } else {
                            .notAttempted
                        }
                    #endif
                    let includeCopyHadFailures = includeCopyResult.map {
                        !$0.skippedSummaries.isEmpty || !$0.errorSummaries.isEmpty
                    } ?? false
                    // Opt-in untracked copies are not part of the parent snapshot's ignored-file
                    // model, so they conservatively disable receipt reuse.
                    var includeCopyWasComplete = reusableReceiptDestinationIsEligible
                        && !includeCopyHadFailures
                        && (includeCopyResult.map {
                            $0.copiedCount == $0.matchedCount
                                && $0.copiedRelativePaths.count == $0.copiedCount
                                && $0.copiedUntrackedCount == 0
                        } ?? true)
                    #if DEBUG
                        if consumeReceiptCreationFailureForTesting(
                            .includeCopyIncomplete,
                            correlationID: initializationContext?.correlationID
                        ) {
                            includeCopyWasComplete = false
                        }
                        receiptDecision?.includeCopyResultPresent = includeCopyResult != nil
                        receiptDecision?.includeCopyComplete = includeCopyWasComplete
                        receiptDecision?.includeCopyHadFailures = includeCopyHadFailures
                        receiptDecision?.targetLayoutPresent = targetLayout != nil
                        receiptDecision?.targetLayoutLinked = targetLayout?.isLinkedWorktree
                        if let sourceLayout, let targetLayout {
                            receiptDecision?.commonDirectoryMatch = Self.receiptMatch(
                                sourceLayout.commonDir.standardizedFileURL.path
                                    == targetLayout.commonDir.standardizedFileURL.path
                            )
                        }
                        if let sourceDescriptor = worktrees.first(where: {
                            $0.path == repoURL.standardizedFileURL.path
                        }) {
                            receiptDecision?.repositoryIDDigest = WorktreeStartupInstrumentation
                                .receiptDecisionDigest(
                                    sourceDescriptor.repository.repositoryID,
                                    domain: .repositoryID
                                )
                            receiptDecision?.repositoryIDMatch = Self.receiptMatch(
                                sourceDescriptor.repository.repositoryID == created.repository.repositoryID
                            )
                        }
                        if let parentEvidence, let targetAuthority {
                            receiptDecision?.repositoryNamespaceMatch = Self.receiptMatch(
                                parentEvidence.lease.snapshot.repositoryNamespace
                                    == targetAuthority.repositoryNamespace
                            )
                            receiptDecision?.targetPrefixMatch = Self.receiptMatch(
                                targetAuthority.repositoryRelativeRootPrefix
                                    == initializationContext?.repositoryRelativeRootPrefix
                            )
                            receiptDecision?.targetTreeAuthorityMatch = Self.receiptMatch(
                                targetAuthority.treeOID == parentEvidence.baseTree
                            )
                        }
                    #endif

                    let receipt: GitWorktreeCreationReceipt? = if let initializationContext,
                                                                  let parentEvidence,
                                                                  let targetLayout,
                                                                  let targetAuthority,
                                                                  let witnessCoverage
                    {
                        GitWorktreeCreationReceipt(
                            id: UUID(),
                            agentSessionID: initializationContext.agentSessionID,
                            correlationID: initializationContext.correlationID,
                            standardizedLogicalRootPath: initializationContext.standardizedLogicalRootPath,
                            expectedOwnerBindingGeneration: initializationContext.expectedOwnerBindingGeneration,
                            mutationID: mutationToken?.id ?? UUID(),
                            parentSnapshotIdentity: parentEvidence.snapshot.identity,
                            parentCompatibilityKey: parentEvidence.snapshot.compatibilityKey,
                            parentAuthorityBefore: parentEvidence.lease.snapshot,
                            targetAuthorityAfter: targetAuthority,
                            requestedBaseRef: mutationRequest.baseRef,
                            resolvedBaseTreeOID: parentEvidence.baseTree,
                            repositoryRelativeRootPrefix: initializationContext.repositoryRelativeRootPrefix,
                            plannedTargetPath: mutationRequest.path.standardizedFileURL.path,
                            actualTargetPath: created.path,
                            exactCopiedRelativePaths: includeCopyResult?.copiedRelativePaths ?? [],
                            includeCopyHadFailures: includeCopyHadFailures,
                            includeCopyWasComplete: includeCopyWasComplete,
                            destinationIsAppManaged: destinationIsAppManaged,
                            worktree: created,
                            targetLayout: targetLayout,
                            witnessCoverage: witnessCoverage,
                            expiresAtUptimeNanoseconds: witnessCoverage.endedAtUptimeNanoseconds
                                + UInt64(60 * NSEC_PER_SEC)
                        )
                    } else {
                        nil
                    }
                    let initializationFallbackReason: WorkspaceRootSeedFallbackReason? = if initializationContext?.observeReceipt == true {
                        if !destinationIsAppManaged {
                            .unsupportedDestination
                        } else if !includeCopyWasComplete {
                            .includeCopyFailure
                        } else if receipt == nil {
                            .authorityUnstable
                        } else {
                            nil
                        }
                    } else {
                        nil
                    }
                    #if DEBUG
                        if let initializationContext,
                           var receiptDecision,
                           receiptCreationTerminalClaim?.claim() == true
                        {
                            receiptDecision.receiptEmitted = receipt != nil
                            receiptDecision.receiptFallbackReason = receipt?.fallbackReason()
                            receiptDecision.initializationFallbackReason = initializationFallbackReason
                            receiptDecision.outcome = receipt == nil ? .receiptAbsent : .receiptEmitted
                            WorktreeStartupInstrumentation.recordReceiptCreationDecision(
                                correlationID: initializationContext.correlationID,
                                decision: receiptDecision
                            )
                        }
                    #endif
                    #if DEBUG
                        let benchmarkPostMutationFinished = DispatchTime.now().uptimeNanoseconds
                        WorktreeStartupInstrumentation.recordBenchmarkMutationWork(
                            tag: WorktreeStartupInstrumentation.currentBenchmarkMetricTag,
                            mutationDurationMicroseconds: (
                                benchmarkMutationFinished - benchmarkMutationStarted
                            ) / 1000,
                            postMutationFinalizationMicroseconds: (
                                benchmarkPostMutationFinished - benchmarkPostMutationStarted
                            ) / 1000
                        )
                    #endif
                    return GitWorktreeCreateResult(
                        descriptor: created,
                        includeCopyResult: includeCopyResult,
                        checkoutReport: checkoutReport,
                        initializationReceipt: receipt,
                        initializationFallbackReason: initializationFallbackReason
                    )
                } catch is CancellationError {
                    let witnessCoverage: GitWorktreeCreationWitnessCoverage? = if let activeWitnessSession = witnessSession {
                        await creationReceiptCoordinator.finish(activeWitnessSession)
                    } else {
                        nil
                    }
                    if let mutationToken {
                        await workspaceStateAuthority.finishMutation(mutationToken, outcome: .cancelled)
                    }
                    #if DEBUG
                        if let initializationContext,
                           var receiptDecision,
                           receiptCreationTerminalClaim?.claim() == true
                        {
                            Self.applyReceiptWitnessCoverage(witnessCoverage, to: &receiptDecision)
                            receiptDecision.outcome = .cancelled
                            WorktreeStartupInstrumentation.recordReceiptCreationDecision(
                                correlationID: initializationContext.correlationID,
                                decision: receiptDecision,
                                terminal: true
                            )
                        }
                    #endif
                    throw CancellationError()
                } catch {
                    let witnessCoverage: GitWorktreeCreationWitnessCoverage? = if let activeWitnessSession = witnessSession {
                        await creationReceiptCoordinator.finish(activeWitnessSession)
                    } else {
                        nil
                    }
                    if let mutationToken {
                        await workspaceStateAuthority.finishMutation(mutationToken, outcome: .failed)
                    }
                    #if DEBUG
                        if let initializationContext,
                           var receiptDecision,
                           receiptCreationTerminalClaim?.claim() == true
                        {
                            Self.applyReceiptWitnessCoverage(witnessCoverage, to: &receiptDecision)
                            receiptDecision.outcome = .failed
                            WorktreeStartupInstrumentation.recordReceiptCreationDecision(
                                correlationID: initializationContext.correlationID,
                                decision: receiptDecision,
                                terminal: true
                            )
                        }
                    #endif
                    throw error
                }
            }
        } catch {
            #if DEBUG
                if let initializationContext,
                   var receiptDecision = initialReceiptDecision,
                   receiptCreationTerminalClaim?.claim() == true
                {
                    receiptDecision.outcome = error is CancellationError ? .cancelled : .failed
                    WorktreeStartupInstrumentation.recordReceiptCreationDecision(
                        correlationID: initializationContext.correlationID,
                        decision: receiptDecision,
                        terminal: true
                    )
                }
            #endif
            throw error
        }
    }

    func reusableParentEvidence(
        layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix
    ) async throws -> (lease: GitWorkspaceAuthorityLease, snapshot: WorkspaceRootReusableSnapshot)? {
        #if DEBUG
            let diagnosticTrace = Self.currentReceiptParentLookupTrace
        #endif
        let currentLease = try? await currentAuthorityLease(layout: layout, prefix: prefix)
        #if DEBUG
            diagnosticTrace?.currentLeasePresent = currentLease != nil
            if let currentLease {
                diagnosticTrace?.currentLeaseCurrentAtSnapshotLookup = await workspaceStateAuthority.isCurrent(
                    currentLease
                )
            }
        #endif
        if let currentLease {
            let currentSnapshot = await workspaceStateAuthority.currentReusableSnapshot(capturedUsing: currentLease)
            #if DEBUG
                diagnosticTrace?.currentSnapshotPresent = currentSnapshot != nil
                diagnosticTrace?.currentSnapshotContentAddressValid = currentSnapshot?.hasValidContentAddress()
                diagnosticTrace?.currentSnapshotSHA256 = currentSnapshot?.identity.sha256
            #endif
            if let currentSnapshot {
                #if DEBUG
                    diagnosticTrace?.route = .currentAlias
                    diagnosticTrace?.failure = .none
                #endif
                return (currentLease, currentSnapshot)
            }
            #if DEBUG
                diagnosticTrace?.failure = .currentSnapshotUnavailable
            #endif
        } else {
            #if DEBUG
                diagnosticTrace?.currentLeaseCurrentAtSnapshotLookup = false
                diagnosticTrace?.failure = .currentLeaseUnavailable
            #endif
        }

        var discoveryObservation: GitWorkspaceMetadataMonitor.RetainToken?
        var replacementObservation: GitWorkspaceMetadataMonitor.RetainToken?
        do {
            let discoveryToken: GitWorkspaceMetadataMonitor.RetainToken
            do {
                discoveryToken = try await workspaceStateAuthority.retainMetadataObservation(for: layout)
            } catch {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryObservationUnavailable
                #endif
                throw error
            }
            discoveryObservation = discoveryToken
            let discovery = try await workspaceAuthoritySnapshot(in: layout, prefix: prefix)
            let discoveredExternalPaths = Self.canonicalPathSet(
                discovery.metadata.resolvedExternalAuthorityPaths
            )
            let observation: GitWorkspaceMetadataMonitor.RetainToken
            do {
                observation = try await workspaceStateAuthority.retainMetadataObservation(
                    for: layout,
                    additionalAuthorityPaths: discovery.metadata.resolvedExternalAuthorityPaths
                )
            } catch {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryObservationUnavailable
                #endif
                throw error
            }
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
            case .failure:
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryCollectionUnavailable
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            let captured = try await workspaceAuthoritySnapshot(in: layout, prefix: prefix)
            guard Self.canonicalPathSet(captured.metadata.resolvedExternalAuthorityPaths) == discoveredExternalPaths else {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .externalAuthorityChanged
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            guard await workspaceStateAuthority.metadataObservationIsCurrent(
                observation,
                for: layout,
                additionalAuthorityPaths: captured.metadata.resolvedExternalAuthorityPaths,
                expectedAcceptedWatermark: captureToken.acceptedMetadataWatermark
            ) else {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryObservationStale
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            let lease: GitWorkspaceAuthorityLease
            switch await workspaceStateAuthority.install(captured.snapshot, capturedUsing: captureToken) {
            case let .success(value): lease = value
            case .failure:
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryInstallFailed
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            guard let snapshot = await workspaceStateAuthority.reusableSnapshot(compatibleWith: captured.snapshot) else {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .compatibleSnapshotMissing
                #endif
                await workspaceStateAuthority.releaseMetadataObservation(observation)
                return nil
            }
            replacementObservation = nil
            guard await workspaceStateAuthority.admitReusableSnapshot(
                snapshot,
                capturedUsing: lease,
                observationToken: observation
            ) else {
                #if DEBUG
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .recoveryAdmissionFailed
                #endif
                return nil
            }
            #if DEBUG
                diagnosticTrace?.route = .recovered
                diagnosticTrace?.failure = .none
            #endif
            return (lease, snapshot)
        } catch {
            #if DEBUG
                if diagnosticTrace?.route != .failed {
                    diagnosticTrace?.route = .failed
                    diagnosticTrace?.failure = .unexpected
                }
            #endif
            if let discoveryObservation {
                await workspaceStateAuthority.releaseMetadataObservation(discoveryObservation)
            }
            if let replacementObservation {
                await workspaceStateAuthority.releaseMetadataObservation(replacementObservation)
            }
            throw error
        }
    }

    // Collects a point-in-time target authority only through the authority's
    // generation/watermark conditional install. The observation is held until
    // the installed lease is proven current, then discarded with the immutable
    // snapshot; milestone 8B never serves from this evidence.
}

// MARK: - Shell Escaping Extension

private extension String {
    /// Returns a single-quoted string the shell treats as one token
    var shellEscaped: String {
        replacingOccurrences(of: "'", with: "'\\''").surrounding(with: "'")
    }

    func surrounding(with quote: String) -> String {
        quote + self + quote
    }
}

private extension Sequence<String> {
    func shellEscaped() -> [String] {
        map(\.shellEscaped)
    }
}
