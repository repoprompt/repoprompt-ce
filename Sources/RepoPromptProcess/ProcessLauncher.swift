import Darwin
import Foundation
import RepoPromptShared

package struct SpawnedProcess: @unchecked Sendable {
    package init(pid: pid_t, processGroupID: pid_t?, stdin: FileHandle?, stdinDescriptor: Int32?, stdout: FileHandle, stderr: FileHandle) {
        self.pid = pid
        self.processGroupID = processGroupID
        self.stdin = stdin
        self.stdinDescriptor = stdinDescriptor
        self.stdout = stdout
        self.stderr = stderr
    }

    package let pid: pid_t
    package let processGroupID: pid_t?
    package let stdin: FileHandle?
    package let stdinDescriptor: Int32?
    package let stdout: FileHandle
    package let stderr: FileHandle
}

package enum ProcessLauncherError: LocalizedError {
    case pipeCreationFailed(label: String, errno: Int32)
    case descriptorConfigurationFailed(label: String, fd: Int32, underlying: POSIXDescriptorConfigurationError)
    case spawnFileActionsFailed(operation: String, errno: Int32)
    case changeDirectoryFailed(path: String, errno: Int32)
    case spawnAttributesFailed(operation: String, errno: Int32)
    case spawnFailed(errno: Int32)

    package var errorDescription: String? {
        let reason = String(cString: strerror(Int32(processLaunchFailure.code)))
        switch self {
        case .changeDirectoryFailed(let path, ENOENT):
            return "Can’t find the folder “\(path)”. It may have been moved or deleted."
        case .changeDirectoryFailed(let path, ENOTDIR):
            return "“\(path)” is no longer a folder. The original folder may have been moved or deleted."
        case let .changeDirectoryFailed(path, _):
            return "Can’t open the folder “\(path)”. \(reason)"
        case let .pipeCreationFailed(label, _):
            return "Can’t create the \(label) pipe. \(reason)"
        case let .descriptorConfigurationFailed(label, _, _):
            return "Can’t configure the \(label) pipe. \(reason)"
        case .spawnFileActionsFailed, .spawnAttributesFailed:
            return "Can’t prepare the process for launch. \(reason)"
        case .spawnFailed:
            return "Can’t start the process. \(reason)"
        }
    }

    package var processLaunchFailure: (domain: String, code: Int) {
        let errnoValue: Int32 = switch self {
        case let .pipeCreationFailed(_, errnoValue),
             let .spawnFileActionsFailed(_, errnoValue),
             let .changeDirectoryFailed(_, errnoValue),
             let .spawnAttributesFailed(_, errnoValue),
             let .spawnFailed(errnoValue):
            errnoValue
        case let .descriptorConfigurationFailed(_, _, underlying):
            underlying.errnoValue
        }
        return (NSPOSIXErrorDomain, Int(errnoValue))
    }
}

package typealias ProviderProcessLaunchPolicy = RepoPromptShared.ProviderProcessLaunchPolicy

package enum ProcessLauncher {
    #if DEBUG
        package static let onSpawnedOutputWritersForTestingTaskLocal = BoxedTaskLocal<(@Sendable (Int32, Int32) -> Void)?>(nil)
        package static var onSpawnedOutputWritersForTesting: (@Sendable (Int32, Int32) -> Void)? {
            onSpawnedOutputWritersForTestingTaskLocal.get()
        }
    #endif

    package enum Purpose: Equatable {
        case tool
        case provider
    }

    package static func spawn(
        command: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        purpose: Purpose = .provider,
        allowsProviderProcessLaunchForTesting: Bool = false,
        mergeStandardError: Bool = false,
        terminalDescriptor: Int32? = nil
    ) throws -> SpawnedProcess {
        try spawn(
            command: command,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            initializationFailure: nil,
            mergeStandardError: mergeStandardError,
            terminalDescriptor: terminalDescriptor,
            purpose: purpose,
            allowsProviderProcessLaunchForTesting: allowsProviderProcessLaunchForTesting
        )
    }

    #if DEBUG
        package enum DebugInitializationFailure {
            case fileActions(errno: Int32)
            case attributes(errno: Int32)
        }

        package static func debugSpawn(
            command: String,
            arguments: [String],
            environment: [String: String],
            workingDirectory: String?,
            initializationFailure: DebugInitializationFailure
        ) throws -> SpawnedProcess {
            let failure: InitializationFailure = switch initializationFailure {
            case let .fileActions(errno): .fileActions(errno: errno)
            case let .attributes(errno): .attributes(errno: errno)
            }
            return try spawn(
                command: command,
                arguments: arguments,
                environment: environment,
                workingDirectory: workingDirectory,
                initializationFailure: failure,
                purpose: .tool,
                allowsProviderProcessLaunchForTesting: false
            )
        }
    #endif

    private enum InitializationFailure {
        case fileActions(errno: Int32)
        case attributes(errno: Int32)
    }

    private static func spawn(
        command: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        initializationFailure: InitializationFailure?,
        mergeStandardError: Bool = false,
        terminalDescriptor: Int32? = nil,
        purpose: Purpose,
        allowsProviderProcessLaunchForTesting: Bool
    ) throws -> SpawnedProcess {
        if purpose == .provider {
            try ProviderProcessLaunchPolicy.check(allowsLaunchInTests: allowsProviderProcessLaunchForTesting)
        }

        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]

        func closePipe(_ pipe: inout [Int32]) {
            if pipe[0] != -1 { close(pipe[0]) }
            if pipe[1] != -1 { close(pipe[1]) }
            pipe = [-1, -1]
        }

        func closePipes() {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            closePipe(&stderrPipe)
        }

        func configureCloseOnExec(_ descriptors: [Int32], label: String) throws {
            for fd in descriptors {
                do {
                    try POSIXDescriptorSupport.setCloseOnExec(fd)
                } catch let error as POSIXDescriptorConfigurationError {
                    throw ProcessLauncherError.descriptorConfigurationFailed(label: label, fd: fd, underlying: error)
                }
            }
        }

        guard pipe(&stdinPipe) == 0 else {
            let failure = errno
            throw ProcessLauncherError.pipeCreationFailed(label: "stdin", errno: failure)
        }
        do {
            try configureCloseOnExec(stdinPipe, label: "stdin")
        } catch {
            closePipe(&stdinPipe)
            throw error
        }

        guard pipe(&stdoutPipe) == 0 else {
            let failure = errno
            closePipe(&stdinPipe)
            throw ProcessLauncherError.pipeCreationFailed(label: "stdout", errno: failure)
        }
        do {
            try configureCloseOnExec(stdoutPipe, label: "stdout")
        } catch {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            throw error
        }

        guard pipe(&stderrPipe) == 0 else {
            let failure = errno
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            throw ProcessLauncherError.pipeCreationFailed(label: "stderr", errno: failure)
        }
        do {
            try configureCloseOnExec(stderrPipe, label: "stderr")
        } catch {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            closePipe(&stderrPipe)
            throw error
        }

        _ = FDWriteSupport.configureNoSigPipe(fd: stdinPipe[1])

        var fileActions: posix_spawn_file_actions_t? = nil
        let fileActionsInitResult: Int32 = if case let .fileActions(errno)? = initializationFailure {
            errno
        } else {
            posix_spawn_file_actions_init(&fileActions)
        }
        if fileActionsInitResult != 0 {
            closePipes()
            throw ProcessLauncherError.spawnFileActionsFailed(operation: "init", errno: fileActionsInitResult)
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        func checkFileAction(_ operation: String, result: Int32) throws {
            if result != 0 {
                closePipes()
                throw ProcessLauncherError.spawnFileActionsFailed(operation: operation, errno: result)
            }
        }

        try checkFileAction("adddup2(stdin)", result: posix_spawn_file_actions_adddup2(&fileActions, terminalDescriptor ?? stdinPipe[0], STDIN_FILENO))
        try checkFileAction("adddup2(stdout)", result: posix_spawn_file_actions_adddup2(&fileActions, terminalDescriptor ?? stdoutPipe[1], STDOUT_FILENO))
        // Combined capture must share the child's actual pipe, preserving write order.
        // The returned stderr reader is an empty, independently owned pipe in this mode.
        let stderrWriter = mergeStandardError ? stdoutPipe[1] : stderrPipe[1]
        try checkFileAction("adddup2(stderr)", result: posix_spawn_file_actions_adddup2(&fileActions, terminalDescriptor ?? stderrWriter, STDERR_FILENO))
        try checkFileAction("addclose(stdin write)", result: posix_spawn_file_actions_addclose(&fileActions, stdinPipe[1]))
        try checkFileAction("addclose(stdout read)", result: posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[0]))
        try checkFileAction("addclose(stderr read)", result: posix_spawn_file_actions_addclose(&fileActions, stderrPipe[0]))

        if let workingDirectory {
            let result = workingDirectory.withCString { pointer -> Int32 in
                #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
                    return posix_spawn_file_actions_addchdir_np(&fileActions, pointer)
                #else
                    return 0
                #endif
            }
            if result != 0 {
                closePipe(&stdinPipe)
                closePipe(&stdoutPipe)
                closePipe(&stderrPipe)
                throw ProcessLauncherError.changeDirectoryFailed(path: workingDirectory, errno: result)
            }
        }

        var attributes: posix_spawnattr_t? = nil
        let attributesInitResult: Int32 = if case let .attributes(errno)? = initializationFailure {
            errno
        } else {
            posix_spawnattr_init(&attributes)
        }
        if attributesInitResult != 0 {
            closePipes()
            throw ProcessLauncherError.spawnAttributesFailed(operation: "init", errno: attributesInitResult)
        }
        defer { posix_spawnattr_destroy(&attributes) }

        // Parent-side write paths use no-SIGPIPE hardening; restore the default SIGPIPE and
        // SIGTERM dispositions in spawned children so CLI/tool processes keep normal signal semantics.
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGPIPE)
        sigaddset(&defaultSignals, SIGTERM)

        var spawnFlags: Int16 = 0
        let getFlagsResult = posix_spawnattr_getflags(&attributes, &spawnFlags)
        if getFlagsResult != 0 {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            closePipe(&stderrPipe)
            throw ProcessLauncherError.spawnAttributesFailed(operation: "getflags", errno: getFlagsResult)
        }

        let setSigDefaultResult = posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        if setSigDefaultResult != 0 {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            closePipe(&stderrPipe)
            throw ProcessLauncherError.spawnAttributesFailed(operation: "setsigdefault", errno: setSigDefaultResult)
        }

        // `posix_spawn` otherwise inherits the calling thread's signal mask. Provider launches
        // happen on Swift/GCD executor threads whose masks are not an application-level
        // contract; inheriting a blocked SIGCHLD can strand a child's async process waiter after
        // its shell has exited. Start every provider/tool root from an explicit empty mask.
        var childSignalMask = sigset_t()
        sigemptyset(&childSignalMask)
        let setSigMaskResult = posix_spawnattr_setsigmask(&attributes, &childSignalMask)
        if setSigMaskResult != 0 {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            closePipe(&stderrPipe)
            throw ProcessLauncherError.spawnAttributesFailed(operation: "setsigmask", errno: setSigMaskResult)
        }

        // Place each spawned CLI/provider root in its own process group. Cancellation
        // and timeout cleanup can then signal the whole tool family, not just the
        // direct child PID, which prevents same-PGID descendants from surviving if
        // they are reparented away from the original process tree.
        let setProcessGroupResult = posix_spawnattr_setpgroup(&attributes, 0)
        if setProcessGroupResult != 0 {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            closePipe(&stderrPipe)
            throw ProcessLauncherError.spawnAttributesFailed(operation: "setpgroup", errno: setProcessGroupResult)
        }

        var configuredSpawnFlags = spawnFlags
            | Int16(POSIX_SPAWN_SETSIGDEF)
            | Int16(POSIX_SPAWN_SETSIGMASK)
            | Int16(POSIX_SPAWN_SETPGROUP)
        #if canImport(Darwin)
            configuredSpawnFlags |= Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #endif
        let setFlagsResult = posix_spawnattr_setflags(&attributes, configuredSpawnFlags)
        if setFlagsResult != 0 {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            closePipe(&stderrPipe)
            throw ProcessLauncherError.spawnAttributesFailed(operation: "setflags", errno: setFlagsResult)
        }

        var argv: [UnsafeMutablePointer<CChar>?] = []
        argv.reserveCapacity(arguments.count + 2)
        argv.append(strdup(command))
        for argument in arguments {
            argv.append(strdup(argument))
        }
        argv.append(nil)
        defer {
            for pointer in argv where pointer != nil {
                free(pointer)
            }
        }

        var envp: [UnsafeMutablePointer<CChar>?] = []
        envp.reserveCapacity(environment.count + 1)
        for (key, value) in environment {
            envp.append(strdup("\(key)=\(value)"))
        }
        envp.append(nil)
        defer {
            for pointer in envp where pointer != nil {
                free(pointer)
            }
        }

        var pid: pid_t = 0
        let spawnResult = posix_spawnp(
            &pid,
            command,
            &fileActions,
            &attributes,
            argv,
            envp
        )

        if spawnResult != 0 {
            closePipe(&stdinPipe)
            closePipe(&stdoutPipe)
            closePipe(&stderrPipe)
            // The chdir action runs at spawn time. Distinguish a missing directory from a missing executable.
            if let workingDirectory, spawnResult == ENOENT || spawnResult == ENOTDIR {
                var info = stat()
                if stat(workingDirectory, &info) == 0 {
                    if info.st_mode & S_IFMT != S_IFDIR {
                        throw ProcessLauncherError.changeDirectoryFailed(path: workingDirectory, errno: ENOTDIR)
                    }
                } else if errno == ENOENT || errno == ENOTDIR {
                    throw ProcessLauncherError.changeDirectoryFailed(path: workingDirectory, errno: errno)
                }
            }
            throw ProcessLauncherError.spawnFailed(errno: spawnResult)
        }

        #if DEBUG
            onSpawnedOutputWritersForTesting?(stdoutPipe[1], stderrWriter)
        #endif

        close(stdinPipe[0])
        close(stdoutPipe[1])
        close(stderrPipe[1])

        let stdinHandle = FileHandle(fileDescriptor: stdinPipe[1], closeOnDealloc: true)
        let stdoutHandle = FileHandle(fileDescriptor: stdoutPipe[0], closeOnDealloc: true)
        let stderrHandle = FileHandle(fileDescriptor: stderrPipe[0], closeOnDealloc: true)

        return SpawnedProcess(
            pid: pid,
            processGroupID: pid,
            stdin: stdinHandle,
            stdinDescriptor: stdinPipe[1],
            stdout: stdoutHandle,
            stderr: stderrHandle
        )
    }
}
