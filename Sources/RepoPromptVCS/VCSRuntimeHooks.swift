import Dispatch
import Foundation
import RepoPromptInstrumentation

/// Optional observations only. Callbacks cannot grant repository or filesystem authority.
/// App diagnostics are adapted at composition; the library's default is inert.
package struct VCSRuntimeHooks {
    package typealias GitCommandRecorder = @Sendable (
        _ repository: String,
        _ arguments: [String],
        _ queueWaitMicroseconds: Int,
        _ spawnMicroseconds: Int,
        _ outputBytes: Int
    ) -> Void

    package let gitCommandRecorder: @Sendable () -> GitCommandRecorder
    package let recordGitParse: @Sendable (_ microseconds: Int) -> Void
    package let recordGitCommand: @Sendable (
        _ family: GitProcessCommandFamily,
        _ priority: GitProcessAdmissionPriority,
        _ queueWaitMicroseconds: Int,
        _ durationMicroseconds: Int,
        _ outputByteCount: Int,
        _ cancelled: Bool
    ) -> Void
    #if DEBUG
        package let currentBenchmarkMetricTag: @Sendable () -> (any Sendable)?
        package let recordBenchmarkGitCommand: @Sendable (
            _ tag: (any Sendable)?,
            _ family: GitProcessCommandFamily,
            _ priority: GitProcessAdmissionPriority,
            _ queueWaitMicroseconds: Int,
            _ durationMicroseconds: Int,
            _ outputByteCount: Int,
            _ cancelled: Bool
        ) -> Void
        package let recordBenchmarkMutationLock: @Sendable (
            _ tag: (any Sendable)?,
            _ queueWaitMicroseconds: UInt64,
            _ heldMicroseconds: UInt64
        ) -> Void
    #endif

    #if DEBUG
        package init(
            gitCommandRecorder: @escaping @Sendable () -> GitCommandRecorder = { { _, _, _, _, _ in } },
            recordGitParse: @escaping @Sendable (_ microseconds: Int) -> Void = { _ in },
            recordGitCommand: @escaping @Sendable (
                _ family: GitProcessCommandFamily,
                _ priority: GitProcessAdmissionPriority,
                _ queueWaitMicroseconds: Int,
                _ durationMicroseconds: Int,
                _ outputByteCount: Int,
                _ cancelled: Bool
            ) -> Void = { _, _, _, _, _, _ in },
            currentBenchmarkMetricTag: @escaping @Sendable () -> (any Sendable)? = { nil },
            recordBenchmarkGitCommand: @escaping @Sendable (
                _ tag: (any Sendable)?,
                _ family: GitProcessCommandFamily,
                _ priority: GitProcessAdmissionPriority,
                _ queueWaitMicroseconds: Int,
                _ durationMicroseconds: Int,
                _ outputByteCount: Int,
                _ cancelled: Bool
            ) -> Void = { _, _, _, _, _, _, _ in },
            recordBenchmarkMutationLock: @escaping @Sendable (
                _ tag: (any Sendable)?,
                _ queueWaitMicroseconds: UInt64,
                _ heldMicroseconds: UInt64
            ) -> Void = { _, _, _ in }
        ) {
            self.gitCommandRecorder = gitCommandRecorder
            self.recordGitParse = recordGitParse
            self.recordGitCommand = recordGitCommand
            self.currentBenchmarkMetricTag = currentBenchmarkMetricTag
            self.recordBenchmarkGitCommand = recordBenchmarkGitCommand
            self.recordBenchmarkMutationLock = recordBenchmarkMutationLock
        }
    #else
        package init(
            gitCommandRecorder: @escaping @Sendable () -> GitCommandRecorder = { { _, _, _, _, _ in } },
            recordGitParse: @escaping @Sendable (_ microseconds: Int) -> Void = { _ in },
            recordGitCommand: @escaping @Sendable (
                _ family: GitProcessCommandFamily,
                _ priority: GitProcessAdmissionPriority,
                _ queueWaitMicroseconds: Int,
                _ durationMicroseconds: Int,
                _ outputByteCount: Int,
                _ cancelled: Bool
            ) -> Void = { _, _, _, _, _, _ in }
        ) {
            self.gitCommandRecorder = gitCommandRecorder
            self.recordGitParse = recordGitParse
            self.recordGitCommand = recordGitCommand
        }
    #endif

    private static let storage = Storage()

    package static var current: Self {
        storage.snapshot()
    }

    package static func install(_ hooks: Self) {
        storage.install(hooks)
    }

    package static func measureGitParse<T>(_ work: () throws -> T) rethrows -> T {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        defer {
            let finishedAt = DispatchTime.now().uptimeNanoseconds
            let microseconds = Int(
                clamping: finishedAt >= startedAt ? (finishedAt - startedAt) / 1000 : 0
            )
            current.recordGitParse(microseconds)
        }
        return try work()
    }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var hooks = VCSRuntimeHooks()

        func snapshot() -> VCSRuntimeHooks {
            lock.lock()
            defer { lock.unlock() }
            return hooks
        }

        func install(_ hooks: VCSRuntimeHooks) {
            lock.lock()
            self.hooks = hooks
            lock.unlock()
        }
    }
}

package enum GitRepositoryMutationKind: String, Equatable {
    case worktreeCreate
    case branchSwitch
    case fetch
    case mergeApply
    case mergeCommit
    case mergeContinue
    case mergeAbort
}

package enum GitRepositoryMutationOutcome: String, Equatable {
    case succeeded
    case failed
    case cancelled
}

package struct GitMutationLifecycleToken {
    package let id: UUID
    package let payload: (any Sendable)?

    package init(id: UUID = UUID(), payload: (any Sendable)? = nil) {
        self.id = id
        self.payload = payload
    }
}

package protocol GitMutationLifecycleObserver: Sendable {
    func beginMutation(
        layout: GitRepositoryLayout,
        kind: GitRepositoryMutationKind,
        correlationID: UUID?
    ) async -> GitMutationLifecycleToken?

    func finishMutation(
        _ token: GitMutationLifecycleToken,
        outcome: GitRepositoryMutationOutcome
    ) async
}

/// Separate from `VCSRuntimeHooks` so `RepoPromptWorkspaceContext` can register its
/// process-wide authority mutation observer without needing app-level diagnostics wiring.
package enum GitMutationLifecycleHooks {
    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var provider: (@Sendable () -> (any GitMutationLifecycleObserver)?) = { nil }

        func currentObserver() -> (any GitMutationLifecycleObserver)? {
            lock.lock()
            let currentProvider = provider
            lock.unlock()
            return currentProvider()
        }

        func install(_ provider: @escaping @Sendable () -> (any GitMutationLifecycleObserver)?) {
            lock.lock()
            self.provider = provider
            lock.unlock()
        }
    }

    private static let storage = Storage()

    package static func currentObserver() -> (any GitMutationLifecycleObserver)? {
        storage.currentObserver()
    }

    package static func installDefaultObserverProvider(
        _ provider: @escaping @Sendable () -> (any GitMutationLifecycleObserver)?
    ) {
        storage.install(provider)
    }
}

package enum GitSpoolingCommandError: Error {
    case gitSignal(signal: Int32, stderr: Data)
    case gitFailure(exitCode: Int32, stderr: Data)
}
