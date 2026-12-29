import Foundation
import MCP
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import XCTest

/// Minimal live workspace wiring for monitor-endpoint resolution.
///
/// An oversight endpoint is the full `(window, workspace, tab, session, binding generations)` tuple, so
/// a view model with no workspace manager has no resolvable incarnation at all and every
/// endpoint-scoped path correctly fails closed. Any suite that exercises one therefore needs a real
/// compose-tab binding rather than a bare `session(for:)` tab.
@MainActor
enum AgentSessionLinkEndpointTestSupport {
    /// Installs a one-tab ephemeral workspace and makes it this view model's active workspace.
    ///
    /// - Important: `AgentModeViewModel.workspaceManager` is a **weak** reference, so the caller must
    ///   retain the returned manager for the lifetime of the test. Dropping it silently detaches the
    ///   workspace, and every endpoint-scoped path then correctly — but confusingly — fails closed.
    ///
    /// - Parameter tabName: the compose tab's name, which becomes the endpoint candidate's
    ///   `displayName` and therefore the badge a cross-session delivery is attributed to. Suites that
    ///   never assert on attribution can leave it at the default.
    static func installWorkspace(
        on viewModel: AgentModeViewModel,
        tabID: UUID,
        name: String,
        tabName: String = "T1"
    ) -> WorkspaceManagerViewModel {
        let manager = makeWorkspace(tabID: tabID, name: name, tabName: tabName)
        viewModel.workspaceManager = manager
        viewModel.test_setCurrentTabIDOverride(tabID)
        return manager
    }

    /// Constructs the real owner before eager runtime composition when that is the tested boundary.
    static func makeWorkspace(tabID: UUID, name: String, tabName: String = "T1") -> WorkspaceManagerViewModel {
        let workspaceFiles = WorkspaceFilesViewModel()
        let keyManager = KeyManager(
            secureService: SecureKeysService(secureStorage: TestSecureStorageBackend())
        )
        // These fixtures supply their own provider and catalog state. Keep the endpoint
        // independent of installed CLIs and the prompt's separate stored-key refresh.
        let apiSettings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keyManager),
            keyManager: keyManager,
            loadStoredDataOnInit: false,
            antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false },
            devinRuntimeInstalledProvider: { false }
        )
        let prompt = PromptViewModel(
            fileManager: workspaceFiles,
            apiSettingsViewModel: apiSettings,
            windowID: -1,
            settingsManager: WindowSettingsManager(windowID: -1),
            refreshAvailableModelsOnInit: false
        )
        let manager = WorkspaceManagerViewModel(
            fileManager: workspaceFiles,
            promptViewModel: prompt,
            performInitialWorkspaceActivation: false
        )
        let workspace = WorkspaceModel(
            name: name,
            repoPaths: [],
            ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID, name: tabName)],
            activeComposeTabID: tabID
        )
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        return manager
    }

    /// The exact live incarnation bound to `tabID`, failing the test rather than yielding `nil`.
    static func endpoint(
        _ viewModel: AgentModeViewModel,
        tabID: UUID,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> DomainAgentSessionLinkEndpointIdentity {
        try XCTUnwrap(
            viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID),
            "expected a resolvable oversight endpoint",
            file: file,
            line: line
        )
    }

    /// The claim epoch for one live incarnation, defaulting to a supplement-eligible observer.
    static func epoch(
        _ viewModel: AgentModeViewModel,
        tabID: UUID,
        allowsSupplement: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> AgentSessionLinkPromptEpoch {
        try AgentSessionLinkPromptEpoch(
            endpoint: endpoint(viewModel, tabID: tabID, file: file, line: line),
            allowsSupplement: allowsSupplement
        )
    }
}

/// In-process canonical ingress for the existing session contract fixtures. Routing and endpoint
/// resolution remain controlled by each fixture; this is not socket/PID, packaged, or provider proof.
/// The production host owns registration generations, invocation cancellation and settlement.
@MainActor
final class SessionContractHost {
    let runtime: MCPDomainRuntime
    let connectionID = UUID()
    let windowID: Int
    private let directory: URL
    private var registration: DomainConnectionRegistration?

    init(windowID: Int) {
        self.windowID = windowID
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("session-contract-host-\(UUID())")
        runtime = MCPDomainRuntime(configuration: .init(
            mode: .app, profileIdentifier: "session-contract",
            storageDirectory: directory.appendingPathComponent("authority"),
            workspaceStorageDirectory: directory.appendingPathComponent("workspaces"),
            eventDirectory: directory.appendingPathComponent("events"),
            temporaryDirectory: directory.appendingPathComponent("tmp"), externalReloadInterval: nil
        ))
    }

    func start(_ bindings: [MCPDomainToolBinding]) async throws {
        try await runtime.start()
        try await runtime.toolRegistry.register(
            registrationID: .init(), scope: .window(id: windowID), bindings: bindings
        )
        _ = await runtime.routingCoordinator.registerConnection(connectionID: connectionID, operationID: UUID())
        registration = try await runtime.routingCoordinator.currentRegistration(connectionID: connectionID)
    }

    func call(_ toolName: String, _ arguments: [String: Value]) async throws -> [String: Value] {
        let result = try await invoke(toolName, arguments)
        return try XCTUnwrap(result.objectValue)
    }

    func invoke(_ toolName: String, _ arguments: [String: Value]) async throws -> Value {
        let registration = try XCTUnwrap(registration)
        let invocationID = UUID()
        let resolution = try await runtime.domainHost.resolve(toolName: toolName, scope: .window(id: windowID))
        let security = DomainToolInvocationSecurityContext(
            principal: DomainClientPrincipal(
                principalID: UUID(), stableKey: "session-contract", displayName: "Session contract fixture",
                kind: .appProxy, assurance: .displayNameOnly, processID: nil, runID: nil,
                provider: nil, verifiedIdentityFingerprint: nil
            ),
            connectionID: connectionID, connectionGeneration: registration.generation,
            invocationID: invocationID, runtimeID: runtime.identity.runtimeID,
            runtimeGeneration: runtime.identity.lifecycleGeneration, ephemeralGrantedToolNames: []
        )
        return try await runtime.domainHost.invoke(.init(
            invocationID: invocationID, connectionID: connectionID, resolution: resolution,
            arguments: arguments, securityContext: security
        ))
    }

    func cleanup() async {
        _ = await runtime.shutdown()
        let snapshot = await runtime.domainHost.snapshot()
        XCTAssertEqual(snapshot.activeInvocationCount, 0)
        XCTAssertEqual(snapshot.activeResourceAdmissionLeaseCount, 0)
        XCTAssertEqual(snapshot.resourceAdmissionWaiterCount, 0)
        try? FileManager.default.removeItem(at: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}

/// Deterministic exact identities for presentation-model fixtures that do not construct a live
/// workspace. Production projections never synthesize these identities; they come from authority
/// peer maps.
enum AgentSessionLinkIdentityTestSupport {
    private static let workspaceID = UUID(uuidString: "A0000000-0000-0000-0000-000000000001")!
    private static let tabID = UUID(uuidString: "A0000000-0000-0000-0000-000000000002")!
    private static let bindingID = UUID(uuidString: "A0000000-0000-0000-0000-000000000003")!

    static func endpoint(
        sessionID: UUID,
        windowID: Int = 1,
        workspaceID: UUID? = nil,
        tabID: UUID? = nil,
        bindingID: UUID? = nil,
        transitionGeneration: UInt64 = 1
    ) -> DomainAgentSessionLinkEndpointIdentity {
        DomainAgentSessionLinkEndpointIdentity(
            windowID: windowID,
            workspaceID: workspaceID ?? Self.workspaceID,
            tabID: tabID ?? Self.tabID,
            sessionID: sessionID,
            persistentBindingGeneration: bindingID ?? Self.bindingID,
            bindingTransitionGeneration: transitionGeneration
        )
    }
}
