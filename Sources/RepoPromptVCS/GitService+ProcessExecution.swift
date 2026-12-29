import CryptoKit
import Darwin
import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptProcess

package extension GitService {
    // MARK: - Private Implementation

    // Use AsyncStream to collect pipe output without locks/queues per chunk

    func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func mergedProcessEnvironment(
        baseEnvironment: [String: String],
        shellEnvironment: [String: String]
    ) -> [String: String] {
        var environment = baseEnvironment
        environment.merge(shellEnvironment) { _, new in new }
        return environment
    }

    /// The exact environment this instance's Git subprocesses inherit (memoized on first use).
    func preparedProcessEnvironment() async -> [String: String] {
        await processEnvironment()
    }

    func processEnvironment() async -> [String: String] {
        if let preparedBaseProcessEnvironment {
            return preparedBaseProcessEnvironment
        }
        let shellEnvironment = await CLIEnvironmentCache.shared.environment(enableLogging: false)
        // Another first-use caller may have prepared the environment while this one was suspended;
        // the first prepared environment wins so every caller observes the same snapshot.
        if let preparedBaseProcessEnvironment {
            return preparedBaseProcessEnvironment
        }
        let environment = Self.mergedProcessEnvironment(
            baseEnvironment: inheritedProcessEnvironment,
            shellEnvironment: shellEnvironment
        )
        preparedBaseProcessEnvironment = environment
        return environment
    }

    nonisolated static func isVerifiedReadOnlyGitOperation(_ args: [String]) -> Bool {
        GitReadSafety.isRead(args)
    }

    func withMutationLifecycle<T>(
        at repoURL: URL,
        kind: GitRepositoryMutationKind,
        correlationID: UUID? = nil,
        operation: () async throws -> T
    ) async throws -> T {
        guard let layout = getLayout(for: repoURL),
              let observer = mutationLifecycleObserver ?? GitMutationLifecycleHooks.currentObserver(),
              let token = await observer.beginMutation(
                  layout: layout,
                  kind: kind,
                  correlationID: correlationID
              )
        else {
            return try await operation()
        }
        do {
            let value = try await operation()
            await observer.finishMutation(token, outcome: .succeeded)
            return value
        } catch is CancellationError {
            await observer.finishMutation(token, outcome: .cancelled)
            throw CancellationError()
        } catch {
            await observer.finishMutation(token, outcome: .failed)
            throw error
        }
    }

    nonisolated static func processLaunchFailure(from error: any Error) -> (domain: String, code: Int)? {
        guard let launcherError = error as? ProcessLauncherError else { return nil }
        let failure = launcherError.processLaunchFailure
        return (failure.domain, failure.code)
    }

    func runGit(
        _ args: [String],
        at repoURL: URL,
        env: [String: String] = [:],
        stdin: Data? = nil,
        requiresRepoContext: Bool = true,
        budgetRepoURL: URL? = nil,
        stdoutByteLimit: Int? = nil,
        stderrByteLimit: Int? = nil,
        repositoryBinding: GitProcessRepositoryBinding = .inferred,
        admissionPriority: GitProcessAdmissionPriority = .userInitiatedAuthority,
        admissionDeadline: GitProcessAdmissionDeadline? = nil,
        commandFamily: GitProcessCommandFamily? = nil,
        commandTimeout: Duration = GitService.gitProcessTimeout,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (String, String, Int32) {
        let (stdout, stderr, exitCode) = try await runGitData(
            args,
            at: repoURL,
            env: env,
            stdin: stdin,
            requiresRepoContext: requiresRepoContext,
            budgetRepoURL: budgetRepoURL,
            stdoutByteLimit: stdoutByteLimit,
            stderrByteLimit: stderrByteLimit,
            repositoryBinding: repositoryBinding,
            admissionPriority: admissionPriority,
            admissionDeadline: admissionDeadline,
            commandFamily: commandFamily,
            commandTimeout: commandTimeout,
            beforeCommit: beforeCommit
        )
        return (
            String(data: stdout, encoding: .utf8) ?? "",
            String(data: stderr, encoding: .utf8) ?? "",
            exitCode
        )
    }

    func runGitData(
        _ args: [String],
        at repoURL: URL,
        env: [String: String] = [:],
        stdin: Data? = nil,
        requiresRepoContext: Bool = true,
        budgetRepoURL: URL? = nil,
        stdoutByteLimit: Int? = nil,
        stderrByteLimit: Int? = nil,
        repositoryBinding: GitProcessRepositoryBinding = .inferred,
        admissionPriority: GitProcessAdmissionPriority = .userInitiatedAuthority,
        admissionDeadline: GitProcessAdmissionDeadline? = nil,
        commandFamily: GitProcessCommandFamily? = nil,
        commandTimeout: Duration = GitService.gitProcessTimeout,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (Data, Data, Int32) {
        var environment = await processEnvironment()
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        environment["LANG"] = "C"
        if Self.isVerifiedReadOnlyGitOperation(args) {
            environment["GIT_OPTIONAL_LOCKS"] = "0"
        }

        var readBinding: GitReadRepositoryBinding?
        switch repositoryBinding {
        case .discovery:
            // Native discovery retains Git's ownership checks and may search parents.
            // Never use it to authorize an MCP data read or reuse ambient selectors.
            environment.merge(env) { _, new in new }
            environment = GitReadRepositoryBinding.discoveryEnvironment(environment)
        case .inferred:
            if requiresRepoContext, Self.isVerifiedReadOnlyGitOperation(args) {
                guard let layout = getLayout(for: repoURL) else {
                    return (Data(), Data("Repository metadata is missing at the requested Git read root.".utf8), 128)
                }
                readBinding = try GitReadRepositoryBinding(layout: layout)
                environment.merge(env) { _, new in new }
                environment = GitReadRepositoryBinding.discoveryEnvironment(environment)
                environment["GIT_DIR"] = layout.gitDir.path
                environment["GIT_WORK_TREE"] = layout.workTreeRoot.path
            } else {
                // Preserve the existing explicit binding for gitfile mutations.
                if requiresRepoContext, let layout = getLayout(for: repoURL), layout.isWorktree {
                    environment["GIT_DIR"] = layout.gitDir.path
                    environment["GIT_WORK_TREE"] = layout.workTreeRoot.path
                }
                environment.merge(env) { _, new in new }
            }
        case let .exactObjectRead(layout):
            environment.merge(env) { _, new in new }
            environment = Self.capabilityBoundObjectReadEnvironment(
                baseEnvironment: environment,
                layout: layout
            )
        case let .exactWorktree(layout):
            environment.merge(env) { _, new in new }
            environment = Self.exactWorktreeEnvironment(
                baseEnvironment: environment,
                layout: layout
            )
        }

        let budgetURL = budgetRepoURL ?? repoURL
        let repositoryKey = switch repositoryBinding {
        case .discovery, .inferred:
            getLayout(for: budgetURL)?.commonDir.standardizedFileURL.path
                ?? budgetURL.standardizedFileURL.path
        case let .exactObjectRead(layout):
            layout.commonDir.standardizedFileURL.path
        case let .exactWorktree(layout):
            layout.commonDir.standardizedFileURL.path
        }
        let lease = try await processAdmissionController.acquire(
            repositoryKey: repositoryKey,
            priority: admissionPriority,
            deadline: admissionDeadline
        )
        let hostAdmission = HostGitAdmissionContext(deadline: admissionDeadline)
        do {
            try Task.checkCancellation()
            if let readBinding {
                // Explicit GIT_DIR skips Git's native ownership check. Probe the
                // exact checkout first, without ambient repository selectors, then
                // keep the captured metadata binding for the actual data command.
                // Reuse a recently verified probe when the binding identities (including UID),
                // pointer contents, and global/system Git config files are unchanged.
                let probeEnvironment = readBinding.ownershipProbeEnvironment(environment)
                let probeCacheKey = VerifiedOwnershipProbeKey(
                    bindingKey: readBinding.ownershipProbeCacheKey,
                    gitExecutablePath: gitExecutableURL.path,
                    configEnvironmentFingerprint: Self.ownershipConfigEnvironmentFingerprint(probeEnvironment)
                )
                let now = DispatchTime.now().uptimeNanoseconds
                let hasValidCachedProbe = verifiedOwnershipProbes[probeCacheKey].map { verifiedAt in
                    now >= verifiedAt && (now - verifiedAt) < Self.ownershipProbeCacheTTLNanoseconds
                } ?? false
                if hasValidCachedProbe {
                    try readBinding.revalidate()
                } else {
                    let probe = try await runAdmittedGitData(
                        readBinding.ownershipProbeArguments,
                        at: readBinding.layout.workTreeRoot,
                        environment: probeEnvironment,
                        stdin: nil,
                        diagnosticRepositoryPath: budgetURL.standardizedFileURL.path,
                        processQueueWaitMicroseconds: lease.queueWaitMicroseconds,
                        stdoutByteLimit: 4096,
                        stderrByteLimit: stderrByteLimit,
                        admissionPriority: admissionPriority,
                        commandFamily: .repositoryRead,
                        commandTimeout: commandTimeout,
                        hostAdmission: hostAdmission,
                        readBinding: readBinding
                    )
                    if probe.2 != 0 {
                        throw GitError(message: GitReadSafety.ownershipProbeFailure(exitCode: probe.2, stderr: probe.1))
                    }
                    try readBinding.validateOwnershipProbe(String(decoding: probe.0, as: UTF8.self))
                    if verifiedOwnershipProbes.count >= Self.ownershipProbeCacheLimit {
                        verifiedOwnershipProbes.removeAll(keepingCapacity: true)
                    }
                    verifiedOwnershipProbes[probeCacheKey] = DispatchTime.now().uptimeNanoseconds
                }
                try Task.checkCancellation()
            }
            let result = try await runAdmittedGitData(
                args,
                at: repoURL,
                environment: environment,
                stdin: stdin,
                diagnosticRepositoryPath: budgetURL.standardizedFileURL.path,
                processQueueWaitMicroseconds: readBinding.map { _ in 0 } ?? lease.queueWaitMicroseconds,
                stdoutByteLimit: stdoutByteLimit,
                stderrByteLimit: stderrByteLimit,
                admissionPriority: admissionPriority,
                commandFamily: commandFamily ?? Self.commandFamily(for: args),
                commandTimeout: commandTimeout,
                hostAdmission: hostAdmission,
                readBinding: readBinding,
                beforeCommit: beforeCommit
            )
            await processAdmissionController.release(lease)
            return result
        } catch {
            await processAdmissionController.release(lease)
            throw error
        }
    }

    /// Runs one exact-worktree Git authority command with stdout written
    /// directly to a secure raw spool. Unlike `runGitData`, this path never
    /// concatenates stdout chunks into `Data`; the pipe callback synchronously
    /// applies disk backpressure and refreshes an activity (not total-runtime)
    /// timeout after every successfully persisted chunk.
    func runSpoolingAuthorityGit(
        _ args: [String],
        layout: GitRepositoryLayout,
        environment: [String: String],
        resourcePolicy: GitRawOutputSpoolResourcePolicy,
        priority: GitProcessAdmissionPriority,
        family: GitProcessCommandFamily,
        allowedExitCodes: Set<Int32> = [0]
    ) async throws -> GitRawOutputSpoolLease {
        let admissionDeadline = priority == .rootBootstrap || priority == .userInitiatedAuthority
            ? Self.gitAdmissionDeadline(after: resourcePolicy.activityTimeout)
            : nil
        let admissionLease = try await processAdmissionController.acquire(
            repositoryKey: layout.commonDir.standardizedFileURL.path,
            priority: priority,
            deadline: admissionDeadline
        )
        let hostAdmission = HostGitAdmissionContext(deadline: admissionDeadline)
        do {
            try Task.checkCancellation()
            let (spool, stderr, exitCode, terminationReason) = try await runAdmittedGitSpooling(
                args,
                at: layout.workTreeRoot,
                environment: environment,
                diagnosticRepositoryPath: layout.workTreeRoot.standardizedFileURL.path,
                processQueueWaitMicroseconds: admissionLease.queueWaitMicroseconds,
                resourcePolicy: resourcePolicy,
                admissionPriority: priority,
                commandFamily: family,
                hostAdmission: hostAdmission
            )
            await processAdmissionController.release(admissionLease)
            if terminationReason == .uncaughtSignal {
                throw GitSpoolingCommandError.gitSignal(
                    signal: exitCode,
                    stderr: stderr
                )
            }
            guard allowedExitCodes.contains(exitCode) else {
                throw GitSpoolingCommandError.gitFailure(
                    exitCode: exitCode,
                    stderr: stderr
                )
            }
            return spool
        } catch {
            await processAdmissionController.release(admissionLease)
            throw error
        }
    }

    func runAdmittedGitSpooling(
        _ args: [String],
        at repoURL: URL,
        environment: [String: String],
        diagnosticRepositoryPath: String,
        processQueueWaitMicroseconds: Int,
        resourcePolicy: GitRawOutputSpoolResourcePolicy,
        admissionPriority: GitProcessAdmissionPriority,
        commandFamily: GitProcessCommandFamily,
        hostAdmission: HostGitAdmissionContext? = nil
    ) async throws -> (GitRawOutputSpoolLease, Data, Int32, Process.TerminationReason) {
        let (args, environment) = try await preparePassiveGitRead(
            args, at: repoURL, environment: environment,
            diagnosticRepositoryPath: diagnosticRepositoryPath,
            admissionPriority: admissionPriority, commandTimeout: resourcePolicy.activityTimeout,
            hostAdmission: hostAdmission
        )
        let hostLease = try await acquireHostGitPermit(priority: admissionPriority, deadline: hostAdmission?.takeDeadline())
        defer { hostLease.release() }
        #if DEBUG
            let benchmarkMetricTag = VCSRuntimeHooks.current.currentBenchmarkMetricTag()
        #endif
        let timeoutController = GitProcessActivityTimeoutController()
        let lifecycleController = GitProcessLifecycleController()
        let commandRecorder = VCSRuntimeHooks.current.gitCommandRecorder()
        let spool = try GitRawOutputSpool(resourcePolicy: resourcePolicy)
        let processMetrics = GitProcessMetricsBox()
        let commandStartedAt = DispatchTime.now().uptimeNanoseconds
        let terminationGrace = processTerminationGrace
        let terminationGraceSeconds = Self.timeInterval(from: processTerminationGrace)
        let spawner = processSpawner
        let gitExecutablePath = gitExecutableURL.path

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<
                    (GitRawOutputSpoolLease, Data, Int32, Process.TerminationReason),
                    any Error
                >) in
                let recordCommandOutcome: @Sendable (_ outputByteCount: Int) -> Void = { outputByteCount in
                    commandRecorder(
                        diagnosticRepositoryPath,
                        args,
                        processQueueWaitMicroseconds,
                        processMetrics.spawnMicroseconds,
                        outputByteCount
                    )
                    let commandFinishedAt = DispatchTime.now().uptimeNanoseconds
                    let durationMicroseconds = Int(
                        clamping: commandFinishedAt >= commandStartedAt
                            ? (commandFinishedAt - commandStartedAt) / 1000
                            : 0
                    )
                    let wasCancelled = lifecycleController.cancellationErrorIfRequested() != nil
                    VCSRuntimeHooks.current.recordGitCommand(
                        commandFamily,
                        admissionPriority,
                        processQueueWaitMicroseconds,
                        durationMicroseconds,
                        outputByteCount,
                        wasCancelled
                    )
                    #if DEBUG
                        VCSRuntimeHooks.current.recordBenchmarkGitCommand(
                            benchmarkMetricTag,
                            commandFamily,
                            admissionPriority,
                            processQueueWaitMicroseconds,
                            durationMicroseconds,
                            outputByteCount,
                            wasCancelled
                        )
                    #endif
                }

                func elapsedMicroseconds(since start: UInt64) -> Int {
                    let now = DispatchTime.now().uptimeNanoseconds
                    return Int(clamping: now >= start ? (now - start) / 1000 : 0)
                }

                // Deadline and cancellation accounting starts before the launch
                // call: posix_spawnp is synchronous and cannot be interrupted, so
                // intent that accrues while it is in flight is applied immediately
                // after it returns (`didSpawn` terminates a cancelled child, and
                // the first activity timeout below is charged from `spawnStartedAt`).
                let spawned: SpawnedProcess
                let spawnStartedAt = DispatchTime.now().uptimeNanoseconds
                do {
                    try lifecycleController.checkCancellationBeforeSpawn()
                    let spawnInterval = GitProcessSpawnDiagnostics.beginSpawnInterval(
                        family: commandFamily,
                        priority: admissionPriority
                    )
                    do {
                        spawned = try spawner(gitExecutablePath, args, environment, repoURL.path)
                    } catch {
                        GitProcessSpawnDiagnostics.endSpawnInterval(
                            spawnInterval,
                            family: commandFamily,
                            priority: admissionPriority,
                            spawnMicroseconds: elapsedMicroseconds(since: spawnStartedAt),
                            success: false
                        )
                        throw error
                    }
                    let spawnMicroseconds = elapsedMicroseconds(since: spawnStartedAt)
                    processMetrics.spawnMicroseconds = spawnMicroseconds
                    GitProcessSpawnDiagnostics.endSpawnInterval(
                        spawnInterval,
                        family: commandFamily,
                        priority: admissionPriority,
                        spawnMicroseconds: spawnMicroseconds,
                        success: true
                    )
                } catch {
                    timeoutController.cancel()
                    spool.cancel()
                    recordCommandOutcome(0)
                    continuation.resume(
                        throwing: lifecycleController.cancellationErrorIfRequested() ?? error
                    )
                    return
                }

                let target = GitProcessLifecycleTarget(
                    processIdentifier: spawned.pid,
                    processGroupID: spawned.processGroupID
                )
                let spawnState = lifecycleController.didSpawn(
                    target: target,
                    terminationGrace: terminationGrace
                )
                if spawnState == .running {
                    // Install the spawn-adjusted generation before drains or
                    // callbacks can report newer activity. A later callback may
                    // supersede this generation; the reverse is impossible.
                    let spawnElapsed = Duration.microseconds(elapsedMicroseconds(since: spawnStartedAt))
                    let remainingTimeout = max(Duration.zero, resourcePolicy.activityTimeout - spawnElapsed)
                    lifecycleController.installNormalTimeoutIfActive {
                        timeoutController.schedule(
                            target: target,
                            timeout: remainingTimeout,
                            terminationGrace: terminationGrace
                        )
                    }
                }

                let activityHandler: @Sendable () -> Void = {
                    guard target.isRunning else { return }
                    lifecycleController.installNormalTimeoutIfActive {
                        timeoutController.schedule(
                            target: target,
                            timeout: resourcePolicy.activityTimeout,
                            terminationGrace: terminationGrace
                        )
                    }
                }

                var partialOutDrain: GitProcessPipeSpoolDrain?
                let outDrain: GitProcessPipeSpoolDrain
                let errStream: AsyncStream<Data>
                let errDrain: GitProcessPipeDrain
                do {
                    outDrain = try GitProcessPipeSpoolDrain.make(
                        readingFrom: spawned.stdout,
                        spool: spool,
                        activityHandler: activityHandler
                    )
                    partialOutDrain = outDrain
                    (errStream, errDrain) = try GitProcessPipeDrain.makeStream(
                        readingFrom: spawned.stderr,
                        byteLimit: 64 * 1024
                    )
                } catch {
                    // The child is already running. Terminate and reap it (and
                    // its process group) through the shared authority BEFORE
                    // resuming: the admission lease is released when this call
                    // completes and must never outlive a live child.
                    // No source owns the original handles yet.
                    partialOutDrain?.cancel()
                    spawned.stdin?.closeFile()
                    try? spawned.stdout.close()
                    try? spawned.stderr.close()
                    let pid = spawned.pid
                    let group = spawned.processGroupID
                    Task.detached(priority: .userInitiated) {
                        _ = await ProcessTermination.terminateAndReap(
                            pid: pid,
                            processGroupID: group,
                            sigtermGrace: terminationGraceSeconds
                        )
                        target.markTerminated()
                        timeoutController.cancel()
                        let finalization = lifecycleController.commitFinalization()
                        spool.cancel()
                        recordCommandOutcome(0)
                        if timeoutController.didTimeOut {
                            continuation.resume(throwing: GitProcessCaptureError.timedOut)
                        } else {
                            continuation.resume(
                                throwing: finalization.cancellationError ?? error
                            )
                        }
                    }
                    return
                }

                let errCollector = Task(priority: .userInitiated) { () -> Data in
                    var buffer = Data()
                    for await chunk in errStream where !chunk.isEmpty {
                        buffer.append(chunk)
                    }
                    return buffer
                }

                let stdoutSource = GitProcessPipeDrain.monitor(spawned.stdout) {
                    let finished = outDrain.consumeAvailableData()
                    if outDrain.terminalError != nil {
                        timeoutController.cancel()
                        lifecycleController.requestInternalTermination(terminationGrace: terminationGrace)
                    }
                    return finished
                }
                let stderrSource = GitProcessPipeDrain.monitor(spawned.stderr) {
                    let finished = errDrain.consumeAvailableData()
                    if !finished { activityHandler() }
                    if errDrain.didExceedByteLimit {
                        timeoutController.cancel()
                        lifecycleController.requestInternalTermination(terminationGrace: terminationGrace)
                    }
                    return finished
                }

                // ProcessTermination retains cancellation-independent ownership
                // until the child-exit source performs the sole destructive reap.
                Task.detached(priority: .userInitiated) {
                    let reapOutcome: Result<ProcessExitStatus, any Error>
                    let reapRequiresGroupCleanup: Bool
                    do {
                        reapOutcome = try await .success(
                            ProcessTermination.reapChildStatus(
                                pid: spawned.pid,
                                beforeReap: { target.markTerminated() }
                            )
                        )
                        reapRequiresGroupCleanup = false
                    } catch {
                        reapOutcome = .failure(error)
                        reapRequiresGroupCleanup = true
                        // The sole reaper cannot safely issue a second waitpid
                        // after an ownership/error result. Close PID signaling
                        // and constrain recovery to the launcher-owned group.
                        target.markTerminated()
                    }
                    let finalization = lifecycleController.commitFinalization()
                    timeoutController.cancel()
                    if finalization.requiresProcessGroupCleanup
                        || timeoutController.didTimeOut
                        || reapRequiresGroupCleanup
                    {
                        await ProcessTermination.terminateProcessGroupAfterRootReap(
                            processGroupID: spawned.processGroupID,
                            sigtermGrace: terminationGraceSeconds
                        )
                    }

                    stdoutSource.cancel()
                    stderrSource.cancel()
                    outDrain.finishReading()
                    errDrain.finishReading()

                    let stderrData = await errCollector.value
                    let stdoutResult: Result<GitRawOutputSpoolLease, any Error>
                    do {
                        stdoutResult = try .success(spool.finish())
                    } catch {
                        stdoutResult = .failure(error)
                    }

                    let stdoutFailed = switch stdoutResult {
                    case .success: false
                    case .failure: true
                    }
                    if outDrain.terminalError != nil
                        || errDrain.didExceedByteLimit
                        || stdoutFailed,
                        !finalization.requiresProcessGroupCleanup,
                        !timeoutController.didTimeOut
                    {
                        await ProcessTermination.terminateProcessGroupAfterRootReap(
                            processGroupID: spawned.processGroupID,
                            sigtermGrace: terminationGraceSeconds
                        )
                    }

                    let stdoutByteCount: UInt64 = switch stdoutResult {
                    case let .success(lease): lease.byteCount
                    case .failure: 0
                    }
                    let outputByteCount = Int(
                        clamping: stdoutByteCount + UInt64(stderrData.count)
                    )
                    recordCommandOutcome(outputByteCount)

                    if let error = outDrain.terminalError {
                        continuation.resume(throwing: error)
                    } else if case let .failure(error) = stdoutResult {
                        continuation.resume(throwing: error)
                    } else if errDrain.didExceedByteLimit {
                        continuation.resume(throwing: GitProcessCaptureError.stderrByteLimitExceeded)
                    } else if timeoutController.didTimeOut {
                        continuation.resume(throwing: GitProcessCaptureError.timedOut)
                    } else if let cancellationError = finalization.cancellationError {
                        continuation.resume(throwing: cancellationError)
                    } else if case let .failure(reapFailure) = reapOutcome {
                        continuation.resume(throwing: reapFailure)
                    } else if case let .success(stdoutLease) = stdoutResult,
                              case let .success(exitStatus) = reapOutcome
                    {
                        continuation.resume(returning: (
                            stdoutLease,
                            stderrData,
                            exitStatus.terminationStatus,
                            exitStatus.terminationReason
                        ))
                    } else {
                        preconditionFailure("raw spool result was not exhaustive")
                    }
                }

                // Spooling authority commands take no stdin: close immediately so
                // the child sees EOF rather than waiting on an open pipe.
                spawned.stdin?.closeFile()
            }
        }, onCancel: {
            lifecycleController.requestCancellation(terminationGrace: terminationGrace)
            timeoutController.cancel()
        })
    }

    nonisolated static func capabilityBoundObjectReadEnvironment(
        baseEnvironment: [String: String],
        layout: GitRepositoryLayout
    ) -> [String: String] {
        var environment = baseEnvironment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_DIR"] = layout.gitDir.standardizedFileURL.path
        environment["GIT_COMMON_DIR"] = layout.commonDir.standardizedFileURL.path
        environment["GIT_WORK_TREE"] = layout.workTreeRoot.standardizedFileURL.path
        environment["GIT_OBJECT_DIRECTORY"] = layout.commonDir
            .appendingPathComponent("objects", isDirectory: true)
            .standardizedFileURL.path
        environment["GIT_INDEX_FILE"] = layout.gitDir
            .appendingPathComponent("index")
            .standardizedFileURL.path
        environment["GIT_NO_LAZY_FETCH"] = "1"
        environment["GIT_NO_REPLACE_OBJECTS"] = "1"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_LITERAL_PATHSPECS"] = "1"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_SYSTEM"] = "/dev/null"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_COUNT"] = "0"
        environment["GIT_PROTOCOL_FROM_USER"] = "0"
        environment["GIT_ALLOW_PROTOCOL"] = ""
        environment["LC_ALL"] = "C"
        environment["LANG"] = "C"
        return GitReadSafety.environment(environment)
    }

    nonisolated static func exactWorktreeEnvironment(
        baseEnvironment: [String: String],
        layout: GitRepositoryLayout
    ) -> [String: String] {
        var environment = baseEnvironment
        environment["GIT_DIR"] = layout.gitDir.standardizedFileURL.path
        environment["GIT_COMMON_DIR"] = layout.commonDir.standardizedFileURL.path
        environment["GIT_WORK_TREE"] = layout.workTreeRoot.standardizedFileURL.path
        environment["GIT_INDEX_FILE"] = layout.gitDir
            .appendingPathComponent("index")
            .standardizedFileURL.path
        environment["GIT_LITERAL_PATHSPECS"] = "1"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        return environment
    }

    nonisolated static func timeInterval(from duration: Duration) -> TimeInterval {
        let components = duration.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }

    nonisolated static func commandFamily(for args: [String]) -> GitProcessCommandFamily {
        guard let command = args.first else { return .repositoryRead }
        switch command {
        case "status": return .status
        case "ls-files": return .indexManifest
        case "ls-tree": return .treeInventory
        case "diff-tree": return .treeDelta
        case "rev-parse": return .treeResolution
        default:
            return isVerifiedReadOnlyGitOperation(args) ? .repositoryRead : .mutation
        }
    }

    /// Called inside the existing admission lease; the config query uses that
    /// lease too, rather than recursively acquiring a per-repository slot.
    /// Do not cache this result: includes and worktree configuration can change
    /// without changing the main config's modification time.
    func acquireHostGitPermit(
        priority: GitProcessAdmissionPriority,
        deadline: GitProcessAdmissionDeadline?
    ) async throws -> HostResourceBudget.Lease {
        let hostDeadline = deadline.map { value in
            MCPDomainAdmissionDeadline(
                instant: .nanoseconds(Int64(clamping: value.uptimeNanoseconds)),
                now: { .nanoseconds(Int64(clamping: DispatchTime.now().uptimeNanoseconds)) },
                sleep: { try await Task.sleep(for: $0, clock: .suspending) }
            )
        }
        do {
            return try await HostResourceBudget.shared.acquire(
                .subprocess, background: priority == .background || priority == .codemapDemand,
                deadline: hostDeadline
            )
        } catch is MCPDomainAdmissionDeadline.Expired {
            throw GitProcessAdmissionError.deadlineExceeded
        } catch HostResourceBudget.AdmissionError.queueFull {
            throw GitProcessAdmissionError.queueFull
        }
    }

    /// A Git admission deadline bounds the first start, not every command in a
    /// sequential ownership/driver/data sequence. Nested preparation shares this token.
    final class HostGitAdmissionContext: @unchecked Sendable {
        private let lock = NSLock()
        private var deadline: GitProcessAdmissionDeadline?
        package init(deadline: GitProcessAdmissionDeadline?) {
            self.deadline = deadline
        }

        func takeDeadline() -> GitProcessAdmissionDeadline? {
            lock.withLock {
                defer { deadline = nil }
                return deadline
            }
        }
    }

    func preparePassiveGitRead(
        _ args: [String],
        at repoURL: URL,
        environment: [String: String],
        diagnosticRepositoryPath: String,
        admissionPriority: GitProcessAdmissionPriority,
        commandTimeout: Duration,
        hostAdmission: HostGitAdmissionContext? = nil
    ) async throws -> ([String], [String: String]) {
        guard GitReadSafety.isRead(args) else { return (args, environment) }
        try GitReadSafety.validateSupportedRead(args)
        let safeEnvironment = GitReadSafety.environment(environment)
        if GitReadSafety.needsDriverCheck(args), let commandIndex = GitReadSafety.commandIndex(in: args) {
            let query = Array(args.prefix(commandIndex)) + GitReadSafety.driverQuery
            let (configuration, diagnostic, exitCode) = try await runAdmittedGitData(
                query, at: repoURL, environment: safeEnvironment, stdin: nil,
                diagnosticRepositoryPath: diagnosticRepositoryPath,
                processQueueWaitMicroseconds: 0,
                stdoutByteLimit: 1024 * 1024, stderrByteLimit: 64 * 1024,
                admissionPriority: admissionPriority, commandFamily: .repositoryRead,
                commandTimeout: commandTimeout,
                hostAdmission: hostAdmission
            )
            guard exitCode == 0 || (exitCode == 1 && configuration.isEmpty && diagnostic.isEmpty) else {
                throw GitError(message: GitReadSafety.driverQueryFailure(exitCode: exitCode, stderr: diagnostic))
            }
            try GitReadSafety.validateDriverConfiguration(configuration, for: args)
        }
        return (GitReadSafety.arguments(args), safeEnvironment)
    }

    func runAdmittedGitData(
        _ args: [String],
        at repoURL: URL,
        environment: [String: String],
        stdin: Data?,
        diagnosticRepositoryPath: String,
        processQueueWaitMicroseconds: Int,
        stdoutByteLimit: Int?,
        stderrByteLimit: Int?,
        admissionPriority: GitProcessAdmissionPriority,
        commandFamily: GitProcessCommandFamily,
        commandTimeout: Duration,
        hostAdmission: HostGitAdmissionContext? = nil,
        readBinding: GitReadRepositoryBinding? = nil,
        beforeCommit: (@Sendable () async throws -> Void)? = nil
    ) async throws -> (Data, Data, Int32) {
        let (args, environment) = try await preparePassiveGitRead(
            args, at: repoURL, environment: environment,
            diagnosticRepositoryPath: diagnosticRepositoryPath,
            admissionPriority: admissionPriority, commandTimeout: commandTimeout,
            hostAdmission: hostAdmission
        )
        // Preparatory driver queries have settled before this acquisition: never
        // recursively acquire a host token. Return it only after child/pipe settlement.
        let hostLease = try await acquireHostGitPermit(priority: admissionPriority, deadline: hostAdmission?.takeDeadline())
        defer { hostLease.release() }
        #if DEBUG
            let benchmarkMetricTag = VCSRuntimeHooks.current.currentBenchmarkMetricTag()
        #endif
        let timeoutController = GitProcessActivityTimeoutController()
        let lifecycleController = GitProcessLifecycleController()
        let commandRecorder = VCSRuntimeHooks.current.gitCommandRecorder()
        let processMetrics = GitProcessMetricsBox()
        let commandStartedAt = DispatchTime.now().uptimeNanoseconds
        let terminationGrace = processTerminationGrace
        let terminationGraceSeconds = Self.timeInterval(from: processTerminationGrace)
        let spawner = processSpawner
        let gitExecutablePath = gitExecutableURL.path
        #if DEBUG
            let injectedDrainFailure = drainCreationFailureForTesting
        #endif
        let physicalMutationGuard = try await MCPDomainMutationCommitContext.physicalMutationGuard()
        // Passed explicitly to exactly the first mutating process, never inherited by nested reads
        // or child tasks. Resolution, mutation locks and process admission have completed. A later
        // process in an admitted merge cannot repeat this fence and hide already-started effects.
        try await beforeCommit?()

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<(Data, Data, Int32), any Error>) in
                let recordCommandOutcome: @Sendable (_ outputByteCount: Int) -> Void = { outputByteCount in
                    commandRecorder(
                        diagnosticRepositoryPath,
                        args,
                        processQueueWaitMicroseconds,
                        processMetrics.spawnMicroseconds,
                        outputByteCount
                    )
                    let commandFinishedAt = DispatchTime.now().uptimeNanoseconds
                    let durationMicroseconds = Int(
                        clamping: commandFinishedAt >= commandStartedAt
                            ? (commandFinishedAt - commandStartedAt) / 1000
                            : 0
                    )
                    let wasCancelled = lifecycleController.cancellationErrorIfRequested() != nil
                    VCSRuntimeHooks.current.recordGitCommand(
                        commandFamily,
                        admissionPriority,
                        processQueueWaitMicroseconds,
                        durationMicroseconds,
                        outputByteCount,
                        wasCancelled
                    )
                    #if DEBUG
                        VCSRuntimeHooks.current.recordBenchmarkGitCommand(
                            benchmarkMetricTag,
                            commandFamily,
                            admissionPriority,
                            processQueueWaitMicroseconds,
                            durationMicroseconds,
                            outputByteCount,
                            wasCancelled
                        )
                    #endif
                }

                func elapsedMicroseconds(since start: UInt64) -> Int {
                    let now = DispatchTime.now().uptimeNanoseconds
                    return Int(clamping: now >= start ? (now - start) / 1000 : 0)
                }

                // Deadline and cancellation accounting starts before the launch
                // call: posix_spawnp is synchronous and cannot be interrupted, so
                // intent that accrues while it is in flight is applied immediately
                // after it returns (`didSpawn` terminates a cancelled child, and
                // the command timeout below is charged from `spawnStartedAt`).
                let spawned: SpawnedProcess
                let spawnStartedAt = DispatchTime.now().uptimeNanoseconds
                do {
                    try lifecycleController.checkCancellationBeforeSpawn()
                    try physicalMutationGuard?.revalidate()
                    try readBinding?.revalidate()
                    let spawnInterval = GitProcessSpawnDiagnostics.beginSpawnInterval(
                        family: commandFamily,
                        priority: admissionPriority
                    )
                    do {
                        spawned = try spawner(gitExecutablePath, args, environment, repoURL.path)
                    } catch {
                        GitProcessSpawnDiagnostics.endSpawnInterval(
                            spawnInterval,
                            family: commandFamily,
                            priority: admissionPriority,
                            spawnMicroseconds: elapsedMicroseconds(since: spawnStartedAt),
                            success: false
                        )
                        throw error
                    }
                    let spawnMicroseconds = elapsedMicroseconds(since: spawnStartedAt)
                    processMetrics.spawnMicroseconds = spawnMicroseconds
                    GitProcessSpawnDiagnostics.endSpawnInterval(
                        spawnInterval,
                        family: commandFamily,
                        priority: admissionPriority,
                        spawnMicroseconds: spawnMicroseconds,
                        success: true
                    )
                } catch {
                    timeoutController.cancel()
                    recordCommandOutcome(0)
                    continuation.resume(throwing: lifecycleController.cancellationErrorIfRequested() ?? error)
                    return
                }

                let target = GitProcessLifecycleTarget(
                    processIdentifier: spawned.pid,
                    processGroupID: spawned.processGroupID
                )
                let spawnState = lifecycleController.didSpawn(
                    target: target,
                    terminationGrace: terminationGrace
                )
                if spawnState == .running {
                    // Install the spawn-adjusted timeout before any output
                    // callback or reaper can observe the child.
                    let spawnElapsed = Duration.microseconds(elapsedMicroseconds(since: spawnStartedAt))
                    let remainingTimeout = max(Duration.zero, commandTimeout - spawnElapsed)
                    lifecycleController.installNormalTimeoutIfActive {
                        timeoutController.schedule(
                            target: target,
                            timeout: remainingTimeout,
                            terminationGrace: terminationGrace
                        )
                    }
                }

                // Build async streams for stdout/stderr and single consumer tasks to collect data.
                // GitProcessPipeDrain serializes readability callbacks with termination/cancellation
                // so a final chunk cannot be read by a callback and then dropped after stream closure.
                var partialOutDrain: GitProcessPipeDrain?
                let outStream: AsyncStream<Data>
                let outDrain: GitProcessPipeDrain
                let errStream: AsyncStream<Data>
                let errDrain: GitProcessPipeDrain
                do {
                    (outStream, outDrain) = try GitProcessPipeDrain.makeStream(
                        readingFrom: spawned.stdout,
                        byteLimit: stdoutByteLimit
                    )
                    partialOutDrain = outDrain
                    #if DEBUG
                        if let injectedDrainFailure {
                            throw injectedDrainFailure
                        }
                    #endif
                    (errStream, errDrain) = try GitProcessPipeDrain.makeStream(
                        readingFrom: spawned.stderr,
                        byteLimit: stderrByteLimit
                    )
                } catch {
                    // The child is already running. Terminate and reap it (and
                    // its process group) through the shared authority BEFORE
                    // resuming: the admission lease is released when this call
                    // completes and must never outlive a live child.
                    // No source owns the original handles yet.
                    partialOutDrain?.cancel()
                    spawned.stdin?.closeFile()
                    try? spawned.stdout.close()
                    try? spawned.stderr.close()
                    let pid = spawned.pid
                    let group = spawned.processGroupID
                    Task.detached(priority: .userInitiated) {
                        _ = await ProcessTermination.terminateAndReap(
                            pid: pid,
                            processGroupID: group,
                            sigtermGrace: terminationGraceSeconds
                        )
                        target.markTerminated()
                        timeoutController.cancel()
                        let finalization = lifecycleController.commitFinalization()
                        recordCommandOutcome(0)
                        if timeoutController.didTimeOut {
                            continuation.resume(throwing: GitProcessCaptureError.timedOut)
                        } else {
                            continuation.resume(
                                throwing: finalization.cancellationError ?? error
                            )
                        }
                    }
                    return
                }

                let outCollector = Task(priority: .userInitiated) { () -> Data in
                    var buf = Data()
                    for await chunk in outStream {
                        if !chunk.isEmpty { buf.append(chunk) }
                    }
                    return buf
                }
                let errCollector = Task(priority: .userInitiated) { () -> Data in
                    var buf = Data()
                    for await chunk in errStream {
                        if !chunk.isEmpty { buf.append(chunk) }
                    }
                    return buf
                }

                let stdoutSource = GitProcessPipeDrain.monitor(spawned.stdout) {
                    let finished = outDrain.consumeAvailableData()
                    if outDrain.didExceedByteLimit {
                        timeoutController.cancel()
                        lifecycleController.requestInternalTermination(terminationGrace: terminationGrace)
                    }
                    return finished
                }
                let stderrSource = GitProcessPipeDrain.monitor(spawned.stderr) {
                    let finished = errDrain.consumeAvailableData()
                    if errDrain.didExceedByteLimit {
                        timeoutController.cancel()
                        lifecycleController.requestInternalTermination(terminationGrace: terminationGrace)
                    }
                    return finished
                }

                // ProcessTermination retains cancellation-independent ownership
                // until the child-exit source performs the sole destructive reap.
                Task.detached(priority: .userInitiated) {
                    let reapOutcome: Result<ProcessExitStatus, any Error>
                    let reapRequiresGroupCleanup: Bool
                    do {
                        reapOutcome = try await .success(
                            ProcessTermination.reapChildStatus(
                                pid: spawned.pid,
                                beforeReap: { target.markTerminated() }
                            )
                        )
                        reapRequiresGroupCleanup = false
                    } catch {
                        reapOutcome = .failure(error)
                        reapRequiresGroupCleanup = true
                        // Never hand an ownership error to a second waitpid.
                        // Recovery is process-group-only after PID signaling closes.
                        target.markTerminated()
                    }

                    // Commit before cleanup so cancellation is linearized while
                    // handlers remain active to drain TERM-time output.
                    let finalization = lifecycleController.commitFinalization()
                    timeoutController.cancel()
                    if finalization.requiresProcessGroupCleanup
                        || timeoutController.didTimeOut
                        || reapRequiresGroupCleanup
                    {
                        await ProcessTermination.terminateProcessGroupAfterRootReap(
                            processGroupID: spawned.processGroupID,
                            sigtermGrace: terminationGraceSeconds
                        )
                    }

                    stdoutSource.cancel()
                    stderrSource.cancel()

                    // Drain bytes that arrived between the last readability callback and
                    // process termination, then close each stream after any in-flight callback.
                    outDrain.finishReading()
                    errDrain.finishReading()

                    let stdoutData = await outCollector.value
                    let stderrData = await errCollector.value
                    if outDrain.didExceedByteLimit || errDrain.didExceedByteLimit,
                       !finalization.requiresProcessGroupCleanup,
                       !timeoutController.didTimeOut
                    {
                        await ProcessTermination.terminateProcessGroupAfterRootReap(
                            processGroupID: spawned.processGroupID,
                            sigtermGrace: terminationGraceSeconds
                        )
                    }

                    recordCommandOutcome(stdoutData.count + stderrData.count)

                    if timeoutController.didTimeOut {
                        continuation.resume(throwing: GitProcessCaptureError.timedOut)
                        return
                    }
                    if let cancellationError = finalization.cancellationError {
                        continuation.resume(throwing: cancellationError)
                        return
                    }
                    if outDrain.didExceedByteLimit {
                        continuation.resume(throwing: GitProcessCaptureError.stdoutByteLimitExceeded)
                        return
                    }
                    if errDrain.didExceedByteLimit {
                        continuation.resume(throwing: GitProcessCaptureError.stderrByteLimitExceeded)
                        return
                    }
                    switch reapOutcome {
                    case let .success(exitStatus):
                        continuation.resume(returning: (stdoutData, stderrData, exitStatus.terminationStatus))
                    case let .failure(reapFailure):
                        continuation.resume(throwing: reapFailure)
                    }
                }

                // If stdin data was provided, write it after the process starts.
                // Use raw FD writes via FDWriteSupport instead of FileHandle.write()
                // because FileHandle.write() throws ObjC NSFileHandleOperationException
                // on broken pipe, which Swift do/catch cannot intercept.
                // If the write fails (e.g. child exited early or task was cancelled),
                // we still let the process terminate normally so stderr and exit code
                // are collected — this preserves fallback logic in runDiff.
                if let stdin, let stdinDescriptor = spawned.stdinDescriptor {
                    do {
                        try FDWriteSupport.writeAll(stdin, to: stdinDescriptor)
                    } catch {
                        // Broken pipe / bad fd — child exited early or was terminated.
                        // Swallow the error; the reaper still collects stdout, stderr,
                        // and the exit code normally, preserving runDiff's pathspec
                        // fallback behavior.
                    }
                }
                // Always close stdin so a git child never waits on an open pipe:
                // EOF is prompt both after writing and when no stdin was provided.
                spawned.stdin?.closeFile()
            }
        }, onCancel: {
            // Keep stdout/stderr drains active until termination. A child may flush more than
            // pipe capacity while handling SIGTERM; closing the drains here can block that
            // flush forever and prevent the reaper from observing process exit.
            lifecycleController.requestCancellation(terminationGrace: terminationGrace)
            timeoutController.cancel()
        })
    }
}

private final class GitProcessMetricsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedSpawnMicroseconds = 0

    var spawnMicroseconds: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedSpawnMicroseconds
        }
        set {
            lock.lock()
            storedSpawnMicroseconds = max(0, newValue)
            lock.unlock()
        }
    }
}
