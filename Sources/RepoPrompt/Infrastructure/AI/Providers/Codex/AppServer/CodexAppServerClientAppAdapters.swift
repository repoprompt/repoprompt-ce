import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptProcess
import RepoPromptWorkspaceContext

extension CodexAppServerClient {
    #if DEBUG
        static func testProcessEnvironmentForCurrentLaunch(baseEnvironment: [String: String]) -> [String: String] {
            DomainChildLaunchEnvironmentBridge.mergingCurrentCarrier(into: baseEnvironment)
        }
    #endif

    init(
        writeFrameHandler: @escaping @Sendable (Int32, Data) throws -> Void = { descriptor, frame in
            try FDWriteSupport.writeAll(frame, to: descriptor)
        },
        livenessProbe: @escaping @Sendable (SpawnedProcess) -> Bool = { process in
            CodexAppServerClient.defaultProcessAppearsAlive(process)
        },
        processSpawnPreparation: @escaping @Sendable () async throws -> Void = {},
        computerUseRuntimeUnavailableMessage: @escaping @Sendable (URL) -> String? = { CodexComputerUseWorkflow.runtimeUnavailableMessage(executableURL: $0) },
        processEnvironmentBuilder: @escaping @Sendable (ProcessEnvironmentRequest) async -> ProcessEnvironmentResult = {
            await ProcessEnvironmentBuilder.build($0)
        },
        runtimeStatePreparer: @escaping @Sendable (CodexRuntimeAuthority.Runtime) throws -> Void = {
            try $0.prepareState()
        },
        launchSnapshot: CodexRuntimeAuthority.LaunchSnapshot = CodexRuntimeAuthority.currentLaunchSnapshot(),
        provisionsRepoPromptMCPOnStart: Bool = true,
        workspaceVoiceOnly: Bool = false,
        optOutNotificationMethods: [String] = [],
        processExitObserverFactory: @escaping @Sendable (pid_t) -> ChildProcessExitObserver = {
            ChildProcessExitObserver.observe(pid: $0)
        },
        expectedAgentPIDRegistrar: ExpectedAgentPIDRegistrar = .serverNetworkManager,
        faultInjection: FaultInjection = .init()
    ) {
        self.init(
            launchHost: CodexAppServerAppLaunchHost(
                computerUseRuntimeUnavailableMessage: computerUseRuntimeUnavailableMessage,
                processEnvironmentBuilder: processEnvironmentBuilder,
                runtimeStatePreparer: runtimeStatePreparer,
                launchSnapshot: launchSnapshot,
                workspaceVoiceOnly: workspaceVoiceOnly
            ),
            writeFrameHandler: writeFrameHandler,
            livenessProbe: livenessProbe,
            processSpawnPreparation: processSpawnPreparation,
            provisionsRepoPromptMCPOnStart: provisionsRepoPromptMCPOnStart,
            optOutNotificationMethods: optOutNotificationMethods,
            processExitObserverFactory: processExitObserverFactory,
            expectedAgentPIDRegistrar: expectedAgentPIDRegistrar,
            faultInjection: faultInjection
        )
    }

    static func computerUseProcessConfigArgs(
        computerUseEnabled: Bool,
        serverEntries: [MCPIntegrationHelper.CodexServerEntry]
    ) throws -> [String] {
        let reserved = serverEntries.filter { $0.normalizedName.caseInsensitiveCompare("computer-use") == .orderedSame }
        guard !computerUseEnabled || reserved.isEmpty else {
            throw ClientError.executableUnavailable(CodexComputerUseWorkflow.collisionMessage)
        }
        var args = reserved.flatMap { ["-c", "mcp_servers.\($0.cliPathComponent).enabled=false"] }
        if computerUseEnabled {
            args += ["-c", "approval_policy=\"on-request\"", "-c", "approvals_reviewer=\"user\""]
        }
        return args
    }
}

extension CodexAppServerClient.ExpectedAgentPIDRegistrar {
    /// Capture the originating policy, never resolve a run's current registration at cleanup.
    static func serverNetworkManager(registration: MCPRunRoutingCleanupReceipt) -> CodexAppServerClient.ExpectedAgentPIDRegistrar {
        .init(
            register: { pid, clientName, runID in
                await ServerNetworkManager.shared.registerExpectedAgentPID(pid, for: clientName, runID: runID, registration: registration)
            },
            clear: { pid, clientName, runID in
                await ServerNetworkManager.shared.clearExpectedAgentPID(pid, for: clientName, runID: runID, registration: registration)
            }
        )
    }

    static let serverNetworkManager = CodexAppServerClient.ExpectedAgentPIDRegistrar(
        register: { pid, clientName, runID in
            await ServerNetworkManager.shared.registerExpectedAgentPID(pid, for: clientName, runID: runID)
        },
        clear: { pid, clientName, runID in
            await ServerNetworkManager.shared.clearExpectedAgentPID(pid, for: clientName, runID: runID)
        }
    )
}

private func codexMCPProvisioningFailure(for runtime: CodexProviderRuntime.Runtime) -> String? {
    let result = CodexIntegrationConfiguration.ensureServerForDiscovery(runtime: runtime)
    guard !result.success else { return nil }
    return result.errorMessage ?? "RepoPrompt could not prepare its owned Codex configuration."
}

struct CodexAppServerAppLaunchHost: CodexAppServerLaunchHost {
    let computerUseRuntimeUnavailableMessage: @Sendable (URL) -> String?
    let processEnvironmentBuilder: @Sendable (ProcessEnvironmentRequest) async -> ProcessEnvironmentResult
    let runtimeStatePreparer: @Sendable (CodexRuntimeAuthority.Runtime) throws -> Void
    let launchSnapshot: CodexRuntimeAuthority.LaunchSnapshot
    var workspaceVoiceOnly: Bool = false

    var applicationVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    func buildEnvironment(enableDebugLogging: Bool) async -> [String: String] {
        let environmentResult = await processEnvironmentBuilder(
            ProcessEnvironmentRequest(purpose: .codexAppServer, enableDebugLogging: enableDebugLogging)
        )
        return environmentResult.environment
    }

    func resolveRuntime(commandName: String, environment: [String: String], additionalPathHints: [String], enableDebugLogging: Bool) -> CodexProviderExecutableResolution {
        CodexProviderHelpers.resolveCodexExecutable(
            commandName: commandName,
            environment: environment,
            additionalPathHints: additionalPathHints,
            launchSnapshot: launchSnapshot,
            logger: enableDebugLogging ? { print("[CodexAppServer] \($0)") } : nil
        )
    }

    func prepareState(for runtime: CodexProviderRuntime.Runtime) throws {
        try runtimeStatePreparer(runtime)
    }

    func processEnvironmentForCurrentLaunch(_ baseEnvironment: [String: String]) -> [String: String] {
        DomainChildLaunchEnvironmentBridge.mergingCurrentCarrier(into: baseEnvironment)
    }

    func filterEnvironment(_ environment: [String: String], explicitOverrides: [String: String]) async -> [String: String] {
        await ProviderEnvironmentFiltering.filter(environment, for: .codexExec, explicitOverrides: explicitOverrides)
    }

    func baseProcessArguments(runtime: CodexProviderRuntime.Runtime, provisionsRepoPromptMCP: Bool, featurePolicy: CodexProcessConfiguration.FeaturePolicy, reasoningSummary: CodexProcessConfiguration.ReasoningSummary?) throws -> [String] {
        if provisionsRepoPromptMCP, let failure = codexMCPProvisioningFailure(for: runtime) {
            throw CodexAppServerClient.ClientError.executableUnavailable(failure)
        }
        let arguments = CodexOverrides.cliConfigArgs(
            toolPolicy: .init(
                toolOutputTokenLimit: CodexOverrides.desiredToolOutputTokenLimit,
                multiAgentEnabled: workspaceVoiceOnly ? false : nil,
                modelReasoningSummary: reasoningSummary
            ),
            featurePolicy: featurePolicy
        ) + rolloutCompressionArguments(for: runtime)
        guard workspaceVoiceOnly else { return arguments }

        // This process exposes the voice coordinator's dynamic tools. Keep its
        // existing Codex account and remove tools inherited from the user's profile.
        let configURL = runtime.statePaths.codexHome.appendingPathComponent("config.toml")
        let config = FileManager.default.fileExists(atPath: configURL.path)
            ? try String(contentsOf: configURL, encoding: .utf8)
            : ""
        let mcpOverrides = CodexIntegrationConfiguration.mcpServerEntries(from: config).map {
            "mcp_servers.\($0.cliPathComponent).enabled=false"
        }
        let voiceOverrides = [
            "features.shell_tool=false", "features.unified_exec=false", "features.code_mode=false",
            "features.code_mode_only=false", "features.apps=false", "features.plugins=false",
            "features.memories=false",
            "features.hooks=false", "features.tool_suggest=false",
            "web_search=\"disabled\"", "realtime.type=\"conversational\""
        ]
        return arguments + (mcpOverrides + voiceOverrides).flatMap { ["-c", $0] }
    }

    private func rolloutCompressionArguments(for runtime: CodexProviderRuntime.Runtime) -> [String] {
        // Opt the verified bundle into Codex's maintenance worker, not a Swift file migration.
        // Custom executables can read the same store but retain their own feature configuration.
        guard case .bundled = runtime.source else { return [] }
        return ["-c", "features.local_thread_store_compression=true"]
    }

    func computerUseProcessArguments(runtime: CodexProviderRuntime.Runtime) throws -> [String] {
        // Probe the actual executable afresh, not cached UI admission or provenance.
        if let message = computerUseRuntimeUnavailableMessage(runtime.executableURL) {
            throw CodexAppServerClient.ClientError.executableUnavailable(message)
        }
        // Synchronous actual armed-runtime config read; no suspension until spawn.
        let runtimeConfigURL = runtime.statePaths.codexHome.appendingPathComponent("config.toml")
        let runtimeConfig = if FileManager.default.fileExists(atPath: runtimeConfigURL.path) {
            try String(contentsOf: runtimeConfigURL, encoding: .utf8)
        } else {
            ""
        }
        return try CodexAppServerClient.computerUseProcessConfigArgs(
            computerUseEnabled: true,
            serverEntries: CodexIntegrationConfiguration.mcpServerEntries(from: runtimeConfig)
        )
    }
}

struct AppCodexSessionPerfRecorder: CodexSessionPerfRecording {
    private let recorder: any AgentModePerfRecording

    init(_ recorder: any AgentModePerfRecording) {
        self.recorder = recorder
    }

    func timestampMSIfEnabled() -> Double? {
        recorder.timestampMSIfEnabled()
    }

    func event(_ name: String, tabID: UUID?, fields: [String: String]) {
        recorder.event(name, tabID: tabID, fields: fields)
    }

    func durationEvent(_ name: String, startMS: Double?, tabID: UUID?) {
        recorder.durationEvent(name, startMS: startMS, tabID: tabID)
    }

    func recordCodexLifecyclePhase(
        _ phase: CodexSessionPerfLifecyclePhase,
        outcome: CodexSessionPerfLifecycleOutcome,
        startMS: Double?,
        tabID: UUID,
        transportGeneration: UInt64?
    ) {
        let mappedPhase: AgentPerfCodexLifecyclePhase = switch phase {
        case .runtimeResolution: .runtimeResolution
        case .provisioning: .provisioning
        case .spawnInitialize: .spawnInitialize
        case .threadStart: .threadStart
        case .threadResume: .threadResume
        case .turnAcceptance: .turnAcceptance
        case .shutdown: .shutdown
        }
        let mappedOutcome: AgentPerfCodexLifecycleOutcome = switch outcome {
        case .succeeded: .succeeded
        case .failed: .failed
        case .cancelled: .cancelled
        }
        recorder.recordCodexLifecyclePhase(
            mappedPhase,
            outcome: mappedOutcome,
            startMS: startMS,
            tabID: tabID,
            transportGeneration: transportGeneration
        )
    }
}

final class AppCodexNativeSessionControllerHost: CodexNativeSessionControllerHost {
    private let approvalPolicyProvider: @Sendable () -> CodexApprovalPolicy
    private let sandboxModeProvider: @Sendable () -> CodexSandboxMode
    private let approvalReviewerProvider: @Sendable () -> CodexApprovalReviewer
    private let userConfiguredPermissionReader: CodexAgentToolPreferences.SecurePermissionReader?
    private let capabilitiesProvider: @MainActor @Sendable () -> CodexCapabilitySettings
    private let goalSupportEnabledProvider: @MainActor @Sendable () -> Bool
    private let reasoningSummariesEnabledProvider: @MainActor @Sendable () -> Bool
    private let memoriesEnabledProvider: (@MainActor @Sendable () -> Bool)?
    private let computerUseEnabledProvider: @MainActor @Sendable () -> Bool
    private let computerUseClientPathProvider: @Sendable () -> String?
    private let mcpServerEntriesProvider: @Sendable () -> [CodexExecServerEntry]
    private let skillExtraRootsProvider: @Sendable () -> [URL]

    init(
        approvalPolicyProvider: @escaping @Sendable () -> CodexApprovalPolicy = { CodexAgentToolPreferences.approvalPolicy() },
        sandboxModeProvider: @escaping @Sendable () -> CodexSandboxMode = { CodexAgentToolPreferences.sandboxMode() },
        approvalReviewerProvider: @escaping @Sendable () -> CodexApprovalReviewer = { CodexAgentToolPreferences.approvalReviewer() },
        userConfiguredPermissionReader: CodexAgentToolPreferences.SecurePermissionReader? = nil,
        capabilitiesProvider: @escaping @MainActor @Sendable () -> CodexCapabilitySettings = { .disabled },
        goalSupportEnabledProvider: @escaping @MainActor @Sendable () -> Bool = { false },
        reasoningSummariesEnabledProvider: @escaping @MainActor @Sendable () -> Bool = { false },
        memoriesEnabledProvider: (@MainActor @Sendable () -> Bool)? = nil,
        computerUseEnabledProvider: @escaping @MainActor @Sendable () -> Bool = { false },
        computerUseClientPathProvider: @escaping @Sendable () -> String? = { CodexNativeSessionController.computerUseClientPath() },
        mcpServerEntriesProvider: @escaping @Sendable () -> [CodexExecServerEntry] = { MCPIntegrationHelper.codexMCPServerEntries() },
        skillExtraRootsProvider: @escaping @Sendable () -> [URL] = { [] }
    ) {
        self.approvalPolicyProvider = approvalPolicyProvider
        self.sandboxModeProvider = sandboxModeProvider
        self.approvalReviewerProvider = approvalReviewerProvider
        self.userConfiguredPermissionReader = userConfiguredPermissionReader
        self.capabilitiesProvider = capabilitiesProvider
        self.goalSupportEnabledProvider = goalSupportEnabledProvider
        self.reasoningSummariesEnabledProvider = reasoningSummariesEnabledProvider
        self.memoriesEnabledProvider = memoriesEnabledProvider
        self.computerUseEnabledProvider = computerUseEnabledProvider
        self.computerUseClientPathProvider = computerUseClientPathProvider
        self.mcpServerEntriesProvider = mcpServerEntriesProvider
        self.skillExtraRootsProvider = skillExtraRootsProvider
    }

    var isDebugLoggingEnabled: Bool {
        UserDefaults.standard.bool(forKey: "enableCodexDebugLogging")
    }

    var rawEventLogFilePathOverride: String? {
        UserDefaults.standard.string(forKey: CodexNativeSessionController.rawEventLogFilePathKey)
    }

    func temporaryRootURL() -> URL {
        WorkspaceContextFilesystemIdentity.identity.temporaryRootURL()
    }

    func recordLastRawEventLogPath(_ path: String) {
        UserDefaults.standard.set(path, forKey: CodexNativeSessionController.lastRawEventLogFilePathKey)
    }

    func resolveFeaturePolicy() async -> CodexSessionFeaturePolicy {
        await MainActor.run {
            CodexSessionFeaturePolicy(
                capabilities: capabilitiesProvider(),
                goalSupportEnabled: goalSupportEnabledProvider(),
                reasoningSummariesEnabled: reasoningSummariesEnabledProvider(),
                memoriesEnabled: memoriesEnabledProvider?(),
                computerUseEnabled: computerUseEnabledProvider()
            )
        }
    }

    func approvalPolicy() -> CodexApprovalPolicy {
        approvalPolicyProvider()
    }

    func sandboxMode() -> CodexSandboxMode {
        sandboxModeProvider()
    }

    func approvalReviewer() -> CodexApprovalReviewer {
        approvalReviewerProvider()
    }

    func prepareRequestPermissions() async {
        await userConfiguredPermissionReader?.prepareRequestPermissions()
    }

    func cachedRequestPermissions() -> CodexRequestPermissions? {
        userConfiguredPermissionReader?.cachedRequestPermissions()
    }

    func mcpServerEntries() -> [CodexExecServerEntry] {
        mcpServerEntriesProvider()
    }

    func computerUseClientPath() -> String? {
        computerUseClientPathProvider()
    }

    func skillExtraRoots() -> [URL] {
        skillExtraRootsProvider()
    }

    func ensureRepoPromptMCPProvisioning(runtime: CodexProviderRuntime.Runtime) async throws {
        if let failure = codexMCPProvisioningFailure(for: runtime) {
            throw AIProviderError.invalidConfiguration(detail: failure)
        }
    }

    func makeSessionRouting() -> any CodexSessionRouting {
        AppCodexSessionRouting()
    }
}

private final class AppCodexSessionRouting: CodexSessionRouting {
    /// Protected by the owning controller's `withEventsStateLock`.
    private(set) var routingCleanupReceipt: MCPRunRoutingCleanupReceipt?
    private(set) var routingCleanupTail: Task<Void, Never>?

    func snapshotRoutingOrigin() -> CodexRoutingOriginSnapshot {
        let origin = routingCleanupReceipt
        let pidRegistrar = origin.map { CodexAppServerClient.ExpectedAgentPIDRegistrar.serverNetworkManager(registration: $0) }
        return CodexRoutingOriginSnapshot(
            pidRegistrar: pidRegistrar,
            isStillCurrent: { current in
                guard let routing = current as? AppCodexSessionRouting else { return false }
                return routing.routingCleanupReceipt == origin && origin?.isConsumed != true
            }
        )
    }

    func takeRoutingCleanupForShutdown() -> (@Sendable () async -> Void)? {
        let tail = routingCleanupTail
        let receipt = routingCleanupReceipt
        routingCleanupTail = nil
        routingCleanupReceipt = nil
        guard tail != nil || receipt != nil else { return nil }
        return {
            await tail?.value
            if let receipt {
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
            }
        }
    }

    func retainRoutingCleanupUnsafe(
        _ receipt: MCPRunRoutingCleanupReceipt,
        runID: UUID,
        windowID: Int
    ) -> Bool {
        guard receipt.runID == runID, receipt.routeID == windowID,
              receipt.routeOwner != nil, !receipt.isConsumed,
              receipt.managerIdentity == ObjectIdentifier(ServerNetworkManager.shared)
        else { return false }
        if let origin = routingCleanupReceipt {
            guard origin.routeOwner === receipt.routeOwner else { return false }
            if origin == receipt { return true }
        }
        let previous = routingCleanupReceipt
        let predecessor = routingCleanupTail
        routingCleanupReceipt = receipt
        if let previous {
            // Keep only the current registration on a reused controller. Older registrations
            // are consumed by an exact-origin task, never by querying today's run policy.
            routingCleanupTail = Task {
                await predecessor?.value
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: previous)
            }
        }
        return true
    }
}

extension CodexNativeSessionController.Options {
    static func agentModeDefault(
        approvalPolicyProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalPolicy = { CodexAgentToolPreferences.approvalPolicy() },
        sandboxModeProvider: @escaping @Sendable () -> CodexAgentToolPreferences.SandboxMode = { CodexAgentToolPreferences.sandboxMode() },
        approvalReviewerProvider: @escaping @Sendable () -> CodexAgentToolPreferences.ApprovalReviewer = { CodexAgentToolPreferences.approvalReviewer() },
        shellToolEnabled: Bool? = nil,
        suppressThirdPartyMCPServers: Bool = false,
        capabilitiesProvider: @escaping @MainActor @Sendable () -> CodexCapabilitySettings = { .disabled },
        goalSupportEnabledProvider: @escaping @MainActor @Sendable () -> Bool = { CodexGoalSupport.isEnabled },
        reasoningSummariesEnabledProvider: @escaping @MainActor @Sendable () -> Bool = { false },
        memoriesEnabledProvider: @escaping @MainActor @Sendable () -> Bool = { false },
        computerUseEnabledProvider: @escaping @MainActor @Sendable () -> Bool = { false },
        computerUseClientPathProvider: @escaping @Sendable () -> String? = { CodexNativeSessionController.computerUseClientPath() },
        mcpServerEntriesProvider: @escaping @Sendable () -> [MCPIntegrationHelper.CodexServerEntry] = { MCPIntegrationHelper.codexMCPServerEntries() },
        contextWindowSelection: CodexContextWindowPreferences.Selection = .codexDefault,
        permissionReader: CodexAgentToolPreferences.SecurePermissionReader = .init(),
        readsUserConfiguredRequestPermissions: Bool = false
    ) -> Self {
        let host = AppCodexNativeSessionControllerHost(
            approvalPolicyProvider: approvalPolicyProvider,
            sandboxModeProvider: sandboxModeProvider,
            approvalReviewerProvider: approvalReviewerProvider,
            userConfiguredPermissionReader: readsUserConfiguredRequestPermissions ? permissionReader : nil,
            capabilitiesProvider: capabilitiesProvider,
            goalSupportEnabledProvider: goalSupportEnabledProvider,
            reasoningSummariesEnabledProvider: reasoningSummariesEnabledProvider,
            memoriesEnabledProvider: memoriesEnabledProvider,
            computerUseEnabledProvider: computerUseEnabledProvider,
            computerUseClientPathProvider: computerUseClientPathProvider,
            mcpServerEntriesProvider: mcpServerEntriesProvider,
            skillExtraRootsProvider: {
                [AgentSupportDirectoryCatalog.globalRootURLs().agentsSkills]
            }
        )
        return Self(
            requestTimeout: 120,
            host: host,
            configOverridesProvider: {
                let featurePolicy = await host.resolveFeaturePolicy()
                let entries = host.mcpServerEntries()
                let permissions = await permissionReader.snapshot(for: entries)
                return CodexNativeSessionController.defaultAppServerConfigOverrides(
                    shellToolEnabled: shellToolEnabled,
                    suppressThirdPartyMCPServers: suppressThirdPartyMCPServers,
                    capabilities: featurePolicy.capabilities,
                    goalSupportEnabled: featurePolicy.goalSupportEnabled,
                    reasoningSummariesEnabled: featurePolicy.reasoningSummariesEnabled,
                    memoriesEnabled: featurePolicy.memoriesEnabled ?? false,
                    computerUseEnabled: featurePolicy.computerUseEnabled,
                    computerUseClientPath: host.computerUseClientPath(),
                    serverEntries: entries,
                    contextWindowSelection: contextWindowSelection,
                    permissionSnapshot: permissions
                )
            },
            authTokensRefreshHandler: nil,
            processModelReasoningSummary: nil
        )
    }
}

extension CodexNativeSessionController {
    convenience init(
        client: CodexAppServerClient,
        runID: UUID,
        tabID: UUID,
        windowID: Int,
        workspacePaths: CodexRuntimeWorkspacePaths,
        options: Options? = nil,
        clientShutdownBehavior: ClientShutdownBehavior = .none,
        expectedMCPClientName: String? = nil,
        requestExecutor: (@Sendable (String, [String: Any]?, TimeInterval?) async throws -> [String: Any])? = nil,
        serverRequestResponseExecutor: (@Sendable (CodexServerRequestReceipt, [String: Any]) async throws -> Void)? = nil,
        hookTrustFaultInjection: HookTrustFaultInjection = .init(),
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) {
        self.init(
            client: client,
            runID: runID,
            tabID: tabID,
            windowID: windowID,
            workspacePaths: workspacePaths,
            options: options ?? Self.Options.agentModeDefault(),
            clientShutdownBehavior: clientShutdownBehavior,
            expectedMCPClientName: expectedMCPClientName,
            requestExecutor: requestExecutor,
            serverRequestResponseExecutor: serverRequestResponseExecutor,
            hookTrustFaultInjection: hookTrustFaultInjection,
            codexPerfRecorder: AppCodexSessionPerfRecorder(perfRecorder)
        )
    }

    static func defaultAppServerConfigOverrides(
        shellToolEnabled: Bool? = nil,
        suppressThirdPartyMCPServers: Bool = false,
        capabilities: CodexCapabilitySettings = .disabled,
        goalSupportEnabled: Bool = false,
        reasoningSummariesEnabled: Bool? = nil,
        memoriesEnabled: Bool = false,
        computerUseEnabled: Bool = false,
        computerUseClientPath: String? = computerUseClientPath(),
        serverEntries: [MCPIntegrationHelper.CodexServerEntry] = MCPIntegrationHelper.codexMCPServerEntries(),
        contextWindowSelection: CodexContextWindowPreferences.Selection = .codexDefault,
        permissionSnapshot: CodexAgentToolPreferences.Snapshot? = nil
    ) -> [String: Any] {
        defaultAppServerConfigOverrides(
            shellToolEnabled: shellToolEnabled,
            suppressThirdPartyMCPServers: suppressThirdPartyMCPServers,
            capabilities: capabilities,
            goalSupportEnabled: goalSupportEnabled,
            reasoningSummariesEnabled: reasoningSummariesEnabled,
            memoriesEnabled: memoriesEnabled,
            computerUseEnabled: computerUseEnabled,
            computerUseClientPath: computerUseClientPath,
            serverEntries: serverEntries,
            contextWindowSelection: contextWindowSelection,
            permissionSnapshot: permissionSnapshot ?? CodexAgentToolPreferences.snapshot(for: serverEntries)
        )
    }

    func routingProcessRegistration() async -> MCPRunRoutingProcessRegistration? {
        guard let routing = sessionRouting as? AppCodexSessionRouting else { return nil }
        let origin = withEventsStateLock {
            isAcceptingRoutingCleanupUnsafe ? routing.routingCleanupReceipt : nil
        }
        guard let origin, !origin.isConsumed,
              let generation = await client.healthyTransportGeneration(),
              let pid = await client.activeExpectedAgentPID(for: origin.runID),
              await client.healthyTransportGeneration() == generation,
              withEventsStateLock({ isAcceptingRoutingCleanupUnsafe && routing.routingCleanupReceipt == origin && !origin.isConsumed })
        else { return nil }
        return .init(receipt: origin, pid: pid)
    }

    #if DEBUG
        func test_waitForRoutingCleanup() async {
            guard let routing = sessionRouting as? AppCodexSessionRouting else { return }
            let tail = withEventsStateLock { routing.routingCleanupTail }
            await tail?.value
        }

        static func test_parseExecCommandEndEventResultJSON(params: [String: Any]) -> String? {
            let controller = CodexNativeSessionController(
                client: CodexAppServerClient(),
                runID: UUID(),
                tabID: UUID(),
                windowID: 1,
                workspacePaths: .uniform(nil)
            )
            return controller.test_parseExecCommandEndEventResultJSON(params: params)
        }
    #endif
}

/// App-owned Codex controllers retain originating MCP routing cleanup without leaking
/// app-only MCP types into `RepoPromptCodexProvider`.
protocol CodexRoutingCleanupRetaining: AnyObject {
    func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool
}

extension CodexNativeSessionController: CodexRoutingCleanupRetaining {
    func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
        guard let routing = sessionRouting as? AppCodexSessionRouting else { return false }
        return withEventsStateLock {
            guard isAcceptingRoutingCleanupUnsafe else { return false }
            return routing.retainRoutingCleanupUnsafe(receipt, runID: runID, windowID: windowID)
        }
    }
}

extension CodexSessionControlling {
    /// Legacy/test controllers cannot silently accept an independently owned routing resource
    /// unless they conform to `CodexRoutingCleanupRetaining`.
    func retainRoutingCleanup(_ receipt: MCPRunRoutingCleanupReceipt) -> Bool {
        (self as? any CodexRoutingCleanupRetaining)?.retainRoutingCleanup(receipt) ?? false
    }
}
