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
    package let isStillCurrent: @Sendable () -> Bool

    package init(
        pidRegistrar: CodexAppServerClient.ExpectedAgentPIDRegistrar? = nil,
        isStillCurrent: @escaping @Sendable () -> Bool = { true }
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
    func snapshotRoutingOrigin() -> CodexRoutingOriginSnapshot
    func takeRoutingCleanupForShutdown() -> (@Sendable () async -> Void)?
}

package struct DefaultCodexNativeSessionControllerHost: CodexNativeSessionControllerHost {
    package var isDebugLoggingEnabled: Bool
    package var rawEventLogFilePathOverride: String?
    package var featurePolicy: CodexSessionFeaturePolicy
    package var defaultApprovalPolicy: CodexApprovalPolicy
    package var defaultSandboxMode: CodexSandboxMode
    package var defaultApprovalReviewer: CodexApprovalReviewer
    package var serverEntries: [CodexExecServerEntry]
    package var extraSkillRoots: [URL]
    package var clientPath: String?

    package init(
        isDebugLoggingEnabled: Bool = false,
        rawEventLogFilePathOverride: String? = nil,
        featurePolicy: CodexSessionFeaturePolicy = .init(),
        defaultApprovalPolicy: CodexApprovalPolicy = .onRequest,
        defaultSandboxMode: CodexSandboxMode = .workspaceWrite,
        defaultApprovalReviewer: CodexApprovalReviewer = .user,
        serverEntries: [CodexExecServerEntry] = [],
        extraSkillRoots: [URL] = [],
        clientPath: String? = nil
    ) {
        self.isDebugLoggingEnabled = isDebugLoggingEnabled
        self.rawEventLogFilePathOverride = rawEventLogFilePathOverride
        self.featurePolicy = featurePolicy
        self.defaultApprovalPolicy = defaultApprovalPolicy
        self.defaultSandboxMode = defaultSandboxMode
        self.defaultApprovalReviewer = defaultApprovalReviewer
        self.serverEntries = serverEntries
        self.extraSkillRoots = extraSkillRoots
        self.clientPath = clientPath
    }

    package func temporaryRootURL() -> URL {
        FileManager.default.temporaryDirectory
    }

    package func recordLastRawEventLogPath(_: String) {}

    package func resolveFeaturePolicy() async -> CodexSessionFeaturePolicy {
        featurePolicy
    }

    package func approvalPolicy() -> CodexApprovalPolicy {
        defaultApprovalPolicy
    }

    package func sandboxMode() -> CodexSandboxMode {
        defaultSandboxMode
    }

    package func approvalReviewer() -> CodexApprovalReviewer {
        defaultApprovalReviewer
    }

    package func prepareRequestPermissions() async {}

    package func cachedRequestPermissions() -> CodexRequestPermissions? {
        nil
    }

    package func mcpServerEntries() -> [CodexExecServerEntry] {
        serverEntries
    }

    package func computerUseClientPath() -> String? {
        clientPath
    }

    package func skillExtraRoots() -> [URL] {
        extraSkillRoots
    }

    package func ensureRepoPromptMCPProvisioning(runtime _: CodexProviderRuntime.Runtime) async throws {}

    package func snapshotRoutingOrigin() -> CodexRoutingOriginSnapshot {
        .init()
    }

    package func takeRoutingCleanupForShutdown() -> (@Sendable () async -> Void)? {
        nil
    }
}
