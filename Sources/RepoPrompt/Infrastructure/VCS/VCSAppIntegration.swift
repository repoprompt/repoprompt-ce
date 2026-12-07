import Foundation
import RepoPromptFileSystem
import RepoPromptVCS
import RepoPromptWorkspaceContext

/// App-owned process composition for `RepoPromptVCS` runtime diagnostics and
/// process-wide mutation-lifecycle hooks.
enum VCSAppIntegration {
    private static let hookInstallation: Void = {
        _ = GitWorkspaceStateAuthority.shared
        WorkspaceGlobalIgnoreDefaultsProvider.install {
            await IgnoreRulesManager.shared.resolvedGlobalIgnoreContent()
        }
        #if DEBUG
            VCSRuntimeHooks.install(VCSRuntimeHooks(
                gitCommandRecorder: {
                    MCPToolWorkCountDiagnostics.gitCommandRecorder()
                },
                recordGitParse: { microseconds in
                    MCPToolWorkCountDiagnostics.recordGitParse(microseconds: microseconds)
                },
                recordGitCommand: { family, priority, queueWaitMicroseconds, durationMicroseconds, outputByteCount, cancelled in
                    WorktreeStartupInstrumentation.recordGitCommand(
                        family: family,
                        priority: priority,
                        queueWaitMicroseconds: queueWaitMicroseconds,
                        durationMicroseconds: durationMicroseconds,
                        outputByteCount: outputByteCount,
                        cancelled: cancelled
                    )
                },
                currentBenchmarkMetricTag: {
                    WorktreeStartupInstrumentation.currentBenchmarkMetricTag
                },
                recordBenchmarkGitCommand: { tag, family, priority, queueWaitMicroseconds, durationMicroseconds, outputByteCount, cancelled in
                    WorktreeStartupInstrumentation.recordBenchmarkGitCommand(
                        tag: tag as? WorktreeStartupInstrumentation.BenchmarkMetricTag,
                        family: family,
                        priority: priority,
                        queueWaitMicroseconds: queueWaitMicroseconds,
                        durationMicroseconds: durationMicroseconds,
                        outputByteCount: outputByteCount,
                        cancelled: cancelled
                    )
                },
                recordBenchmarkMutationLock: { tag, queueWaitMicroseconds, heldMicroseconds in
                    WorktreeStartupInstrumentation.recordBenchmarkMutationLock(
                        tag: tag as? WorktreeStartupInstrumentation.BenchmarkMetricTag,
                        queueWaitMicroseconds: queueWaitMicroseconds,
                        heldMicroseconds: heldMicroseconds
                    )
                }
            ))
        #else
            VCSRuntimeHooks.install(VCSRuntimeHooks(
                gitCommandRecorder: {
                    MCPToolWorkCountDiagnostics.gitCommandRecorder()
                },
                recordGitParse: { microseconds in
                    MCPToolWorkCountDiagnostics.recordGitParse(microseconds: microseconds)
                },
                recordGitCommand: { family, priority, queueWaitMicroseconds, durationMicroseconds, outputByteCount, cancelled in
                    WorktreeStartupInstrumentation.recordGitCommand(
                        family: family,
                        priority: priority,
                        queueWaitMicroseconds: queueWaitMicroseconds,
                        durationMicroseconds: durationMicroseconds,
                        outputByteCount: outputByteCount,
                        cancelled: cancelled
                    )
                }
            ))
        #endif
    }()

    static func installHooks() {
        _ = hookInstallation
    }
}
