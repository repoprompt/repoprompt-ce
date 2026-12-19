import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

// swiftformat:disable:next redundantSendable
package enum CodexSessionPerfLifecyclePhase: String, CaseIterable, Sendable {
    case runtimeResolution = "runtime_resolution"
    case provisioning
    case spawnInitialize = "spawn_initialize"
    case threadStart = "thread_start"
    case threadResume = "thread_resume"
    case turnAcceptance = "turn_acceptance"
    case shutdown
}

// swiftformat:disable:next redundantSendable
package enum CodexSessionPerfLifecycleOutcome: String, CaseIterable, Sendable {
    case succeeded
    case failed
    case cancelled
}

// swiftformat:disable:next redundantSendable
package struct CodexSessionFeaturePolicy: Equatable, Sendable {
    package let capabilities: CodexCapabilitySettings
    package let goalSupportEnabled: Bool
    package let reasoningSummariesEnabled: Bool
    package let memoriesEnabled: Bool?
    package let computerUseEnabled: Bool

    package init(
        capabilities: CodexCapabilitySettings = .disabled,
        goalSupportEnabled: Bool = false,
        reasoningSummariesEnabled: Bool = false,
        memoriesEnabled: Bool? = nil,
        computerUseEnabled: Bool = false
    ) {
        self.capabilities = capabilities
        self.goalSupportEnabled = goalSupportEnabled
        self.reasoningSummariesEnabled = reasoningSummariesEnabled
        self.memoriesEnabled = memoriesEnabled
        self.computerUseEnabled = computerUseEnabled
    }
}

package protocol CodexSessionPerfRecording: Sendable {
    func timestampMSIfEnabled() -> Double?
    func event(_ name: String, tabID: UUID?, fields: [String: String])
    func durationEvent(_ name: String, startMS: Double?, tabID: UUID?)
    func recordCodexLifecyclePhase(
        _ phase: CodexSessionPerfLifecyclePhase,
        outcome: CodexSessionPerfLifecycleOutcome,
        startMS: Double?,
        tabID: UUID,
        transportGeneration: UInt64?
    )
}

package struct NoopCodexSessionPerfRecorder: CodexSessionPerfRecording {
    package init() {}

    package func timestampMSIfEnabled() -> Double? {
        nil
    }

    package func event(_: String, tabID _: UUID?, fields _: [String: String]) {}

    package func durationEvent(_: String, startMS _: Double?, tabID _: UUID?) {}

    package func recordCodexLifecyclePhase(
        _: CodexSessionPerfLifecyclePhase,
        outcome _: CodexSessionPerfLifecycleOutcome,
        startMS _: Double?,
        tabID _: UUID,
        transportGeneration _: UInt64?
    ) {}
}

/// Snapshot of routing origin captured under the controller's state lock at `startOrResume` entry.
// swiftformat:disable:next redundantSendable
package struct CodexRoutingOriginSnapshot: Sendable {
    package let pidRegistrar: CodexAppServerClient.ExpectedAgentPIDRegistrar?
    package let isStillCurrent: @Sendable (any CodexSessionRouting) -> Bool

    package init(
        pidRegistrar: CodexAppServerClient.ExpectedAgentPIDRegistrar?,
        isStillCurrent: @escaping @Sendable (any CodexSessionRouting) -> Bool
    ) {
        self.pidRegistrar = pidRegistrar
        self.isStillCurrent = isStillCurrent
    }
}

/// Host capabilities required by `CodexNativeSessionController` without depending on `RepoPromptApp`.
package protocol CodexNativeSessionControllerHost: Sendable {
    var isDebugLoggingEnabled: Bool { get }
    var rawEventLogFilePathOverride: String? { get }
    func temporaryRootURL() -> URL
    func recordLastRawEventLogPath(_ path: String)

    func resolveFeaturePolicy() async -> CodexSessionFeaturePolicy
    func approvalPolicy() -> CodexApprovalPolicy
    func sandboxMode() -> CodexSandboxMode
    func approvalReviewer() -> CodexApprovalReviewer
    func prepareRequestPermissions() async
    func cachedRequestPermissions() -> CodexRequestPermissions?
    func mcpServerEntries() -> [CodexExecServerEntry]
    func computerUseClientPath() -> String?
    func skillExtraRoots() -> [URL]
    func ensureRepoPromptMCPProvisioning(runtime: CodexProviderRuntime.Runtime) async throws
    func makeSessionRouting() -> any CodexSessionRouting
}

/// Each controller owns a fresh routing context even when callers reuse its options.
/// All access is serialized by that controller's event state lock.
package protocol CodexSessionRouting {
    func snapshotRoutingOrigin() -> CodexRoutingOriginSnapshot
    func takeRoutingCleanupForShutdown() -> (@Sendable () async -> Void)?
}
