import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

enum ContextBuilderResponseDeliveryDrainOutcome: Equatable {
    case drained
    case peerEOFDetached
    case detachedAfterResponseDeliveryDrained
    case failed

    var succeeded: Bool {
        self != .failed
    }

    var transportAlreadyClosed: Bool {
        self == .peerEOFDetached || self == .detachedAfterResponseDeliveryDrained
    }
}

@MainActor
enum ContextBuilderResponseDeliveryDrainResolver {
    static func resolve(
        initiallyDetached: Bool,
        awaitDrain: @MainActor () async -> Bool,
        isAuthoritativeDetached: @MainActor () -> Bool,
        awaitTeardownPublication: @MainActor () async -> ContextBuilderTeardownPublicationOutcome
    ) async -> ContextBuilderResponseDeliveryDrainOutcome {
        if !initiallyDetached, await awaitDrain() { return .drained }

        let publication = await awaitTeardownPublication()
        guard publication.completedDiscoveryCanCommit,
              isAuthoritativeDetached()
        else { return .failed }
        return publication == .peerEOFDetached
            ? .peerEOFDetached
            : .detachedAfterResponseDeliveryDrained
    }
}

/// Coordinates successful child-connection finalization. Each tab-context snapshot must be
/// positively committed before transport termination can trigger connection-backed cleanup.
/// Termination completion is joined before connection/run mappings are removed.
@MainActor
enum ContextBuilderChildConnectionFinalizer {
    typealias AwaitResponseDeliveryDrain = @MainActor (_ connectionID: UUID) async -> Bool
    typealias RequestTermination = @MainActor (_ connectionID: UUID) -> Task<Void, Never>
    typealias CommitContext = @MainActor (_ connectionID: UUID) async -> Bool
    typealias BeforeTerminationRequest = @MainActor () async -> Void
    typealias BeforeTerminationJoin = @MainActor () async -> Void
    typealias CleanupMapping = @MainActor (_ connectionID: UUID) -> Void

    static func finalize(
        connectionIDs: [UUID],
        awaitResponseDeliveryDrain: AwaitResponseDeliveryDrain,
        commitContext: CommitContext,
        beforeTerminationRequest: BeforeTerminationRequest,
        requestTermination: RequestTermination,
        beforeTerminationJoin: BeforeTerminationJoin,
        cleanupMapping: CleanupMapping
    ) async -> Bool {
        for connectionID in connectionIDs {
            guard await awaitResponseDeliveryDrain(connectionID) else { return false }
            guard await commitContext(connectionID) else { return false }
        }

        await beforeTerminationRequest()
        let terminationTasks = connectionIDs.map(requestTermination)
        await beforeTerminationJoin()
        for task in terminationTasks {
            await task.value
        }

        for connectionID in connectionIDs {
            cleanupMapping(connectionID)
        }
        return true
    }
}

enum ContextBuilderGeneratedResponseAuthority {
    case contextOnly
    case generate(mode: HeadlessMode, execution: ResolvedOracleExecution)

    var execution: ResolvedOracleExecution? {
        guard case let .generate(_, execution) = self else { return nil }
        return execution
    }

    var planningModelName: String? {
        execution?.models.map(\.displayName).joined(separator: ", ")
    }
}

struct ContextBuilderResolvedRunAuthority {
    let configuration: ContextBuilderMCPRunConfiguration
    let agentKind: AgentProviderKind
    let modelRaw: String
    /// The frozen OpenCode effort pin for the run's resolved agent+model, captured at run
    /// admission. The run never re-reads the chooser or profile after awaited startup work.
    let modelParameterSelections: [ACPModelParameterSelection]

    init(
        configuration: ContextBuilderMCPRunConfiguration,
        agentKind: AgentProviderKind,
        modelRaw: String,
        modelParameterSelections: [ACPModelParameterSelection] = []
    ) {
        self.configuration = configuration
        self.agentKind = agentKind
        self.modelRaw = modelRaw
        self.modelParameterSelections = modelParameterSelections
    }
}

struct ContextBuilderRunBehavior: Equatable {
    let tokenBudget: Int
    let enhancementMode: PromptEnhancementMode
    let questionTimeoutSeconds: TimeInterval
    let allowClarifyingQuestions: Bool
    let automaticFollowUp: ContextBuilderFollowUpType?

    static func ui(
        settings: ContextBuilderBehaviorSettings,
        selectedFollowUp: ContextBuilderFollowUpType
    ) -> ContextBuilderRunBehavior {
        ContextBuilderRunBehavior(
            tokenBudget: ContextBuilderBudgetResolver.resolveUIBudget(behaviorSettings: settings),
            enhancementMode: settings.enhancementMode,
            questionTimeoutSeconds: settings.questionTimeoutSeconds,
            allowClarifyingQuestions: settings.allowUIClarifyingQuestions,
            automaticFollowUp: settings.followUpAnalysisEnabled ? selectedFollowUp : nil
        )
    }

    static func mcp(
        settings: ContextBuilderBehaviorSettings,
        wantsResponse: Bool,
        targetIsActive: Bool
    ) -> ContextBuilderRunBehavior {
        ContextBuilderRunBehavior(
            tokenBudget: ContextBuilderBudgetResolver.resolveMCPBudget(
                wantsResponse: wantsResponse,
                behaviorSettings: settings
            ),
            enhancementMode: settings.enhancementMode,
            questionTimeoutSeconds: settings.questionTimeoutSeconds,
            allowClarifyingQuestions: targetIsActive && settings.allowMCPClarifyingQuestions,
            automaticFollowUp: nil
        )
    }
}

enum ContextBuilderRunError: LocalizedError {
    case missingRunBehavior

    var errorDescription: String? {
        switch self {
        case .missingRunBehavior:
            "Context Builder run behavior was not captured at run start."
        }
    }
}

struct ContextBuilderMCPRunConfiguration {
    let identity: WorkspaceSelectionIdentity
    let nestedTabContext: MCPTabContextSnapshot
    let providerWorkspacePath: String
    let runBehavior: ContextBuilderRunBehavior
    let responseType: String?
    let generatedResponseAuthority: ContextBuilderGeneratedResponseAuthority
    let isSystemWorkspace: Bool

    var effectiveTokenBudget: Int {
        runBehavior.tokenBudget
    }
}
