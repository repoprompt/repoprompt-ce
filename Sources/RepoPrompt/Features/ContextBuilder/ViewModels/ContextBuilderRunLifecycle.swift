import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

enum ContextBuilderRunOrigin: Equatable {
    case ui
    case mcp(controlToken: UUID)

    var isMCP: Bool {
        if case .mcp = self { return true }
        return false
    }
}

enum ContextBuilderRunTerminalOutcome: Equatable {
    case completed
    case cancelled
    case failed(String)

    var runState: AgentRunState {
        switch self {
        case .completed:
            .completed
        case .cancelled:
            .cancelled
        case let .failed(message):
            .failed(message)
        }
    }
}

enum ContextBuilderRunWaiterResolution: Equatable {
    case snapshot
    case cancellationError
}

struct ContextBuilderRunCancellationSettlementPolicy: Equatable {
    let waiterResolution: ContextBuilderRunWaiterResolution
    let saveHistory: Bool
}

enum ContextBuilderRunCancellationState: Equatable {
    case none
    case requested
    case deferredUntilFinalContextCommitCompletes
    case applied
}

enum ContextBuilderRunCancellationDisposition: Equatable {
    case settleImmediately
    case deferredUntilFinalContextCommitCompletes
    case alreadyRequested
    case terminal
}

@MainActor
final class ContextBuilderRunRecord {
    enum ProviderActivity {
        case firstEvent(type: String)
        case firstRepoPromptTool(name: String)
    }

    struct TeardownPayload {
        let provider: HeadlessAgentProvider?
        let executionTask: Task<Void, Never>?
    }

    let runID: UUID
    let tabID: UUID
    let session: ContextBuilderAgentViewModel.TabSession
    let ownership: AgentRunOwnership
    let origin: ContextBuilderRunOrigin
    let agentKind: AgentProviderKind
    let modelRaw: String
    let modelParameterSelections: [ACPModelParameterSelection]
    let progressReporter: ContextBuilderMCPProgressReporter?
    let activityReporter: ContextBuilderMCPActivityReporter?
    let workspaceContext: ContextBuilderWorkspaceContext?
    let mcpConfiguration: ContextBuilderMCPRunConfiguration?
    let discoveryDeadline: ContinuousClock.Instant?
    private(set) var discoveryBudgetReached = false

    var providerModelOverride: String? {
        let raw = AgentModelCatalog.AgentSelectionSurface.contextBuilder.canonicalStandaloneModelRaw(modelRaw, for: agentKind)
        return raw == AgentModel.defaultModel.rawValue ? nil : raw
    }

    var output = ContextBuilderAssistantOutputAccumulator()
    var executionTask: Task<Void, Never>?
    var previewPublicationTask: Task<Void, Never>?
    var lastPublishedPreview: String?
    var finalContextConnectionIDForDiagnostics: UUID?
    var restoreConfiguration: (() -> Void)?

    private(set) var committedTabSnapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot?
    private var continuation: CheckedContinuation<ContextBuilderAgentViewModel.MCPContextBuilderRunCompletion, Error>?
    private var provider: HeadlessAgentProvider?
    private(set) var finalContextCommitClaimed = false
    private(set) var cancellationState = ContextBuilderRunCancellationState.none
    private(set) var deferredCancellationSettlementPolicy: ContextBuilderRunCancellationSettlementPolicy?
    private(set) var terminalOutcome: ContextBuilderRunTerminalOutcome?
    private(set) var teardownStartedAt: Date?
    private(set) var teardownFinishedAt: Date?
    private(set) var providerDisposalFinished = false
    private(set) var executionTaskFinished = false
    private var teardownSettlementWaiters: [CheckedContinuation<Void, Never>] = []
    private var didBeginProviderStreamProgress = false
    private var didReportRoutingConfirmed = false
    private var didObserveProviderEventAfterRouting = false
    private var didObserveRepoPromptToolAfterRouting = false

    init(
        runID: UUID,
        tabID: UUID,
        session: ContextBuilderAgentViewModel.TabSession,
        ownership: AgentRunOwnership,
        origin: ContextBuilderRunOrigin,
        agentKind: AgentProviderKind,
        modelRaw: String,
        modelParameterSelections: [ACPModelParameterSelection] = [],
        workspaceContext: ContextBuilderWorkspaceContext? = nil,
        mcpConfiguration: ContextBuilderMCPRunConfiguration? = nil,
        discoveryDeadline: ContinuousClock.Instant? = nil,
        continuation: CheckedContinuation<ContextBuilderAgentViewModel.MCPContextBuilderRunCompletion, Error>? = nil,
        restoreConfiguration: (() -> Void)? = nil,
        progressReporter: ContextBuilderMCPProgressReporter? = nil,
        activityReporter: ContextBuilderMCPActivityReporter? = nil
    ) {
        self.runID = runID
        self.tabID = tabID
        self.session = session
        self.ownership = ownership
        self.origin = origin
        self.agentKind = agentKind
        self.modelRaw = modelRaw
        self.modelParameterSelections = modelParameterSelections
        self.workspaceContext = workspaceContext
        self.mcpConfiguration = mcpConfiguration
        self.discoveryDeadline = discoveryDeadline
        self.continuation = continuation
        self.restoreConfiguration = restoreConfiguration
        self.progressReporter = progressReporter
        self.activityReporter = activityReporter
    }

    /// Only a client deadline may end discovery early with a partial selection. Join
    /// the provider reader before checking ownership and entering the normal commit.
    func runDiscoveryStream(
        routeIsCurrent: () async -> Bool,
        operation: @escaping @MainActor () async throws -> ContextBuilderRunTerminalOutcome
    ) async throws -> ContextBuilderRunTerminalOutcome {
        try Task.checkCancellation()
        guard let deadline = discoveryDeadline else { return try await operation() }
        guard deadline > .now else { return .failed("No client call budget remains for discovery. Retry context_builder.") }
        let outcome = try await withThrowingTaskGroup(of: ContextBuilderRunTerminalOutcome?.self) { group in
            group.addTask { @MainActor in
                try Task.checkCancellation()
                guard deadline > .now else { return nil }
                return try await operation()
            }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        try Task.checkCancellation()
        if let outcome { return outcome }
        let routed = await routeIsCurrent()
        try Task.checkCancellation()
        guard routed else {
            return .failed("Context Builder reached the client call budget before its MCP route connected. Retry context_builder.")
        }
        discoveryBudgetReached = true
        return .completed
    }

    func reportProgress(_ phase: ContextBuilderMCPProgressPhase) async {
        await progressReporter?(phase)
    }

    func reportRoutingProgress(_ phase: ContextBuilderMCPProgressPhase) async {
        guard !didBeginProviderStreamProgress else { return }
        if phase == .routingConfirmed {
            didReportRoutingConfirmed = true
        }
        await reportProgress(phase)
    }

    func beginProviderStreamProgress() async {
        guard !didBeginProviderStreamProgress else { return }
        didBeginProviderStreamProgress = true
        if !didReportRoutingConfirmed {
            didReportRoutingConfirmed = true
            await reportProgress(.routingConfirmed)
        }
        await reportProgress(.waitingForProviderStreamEvent)
    }

    func captureProviderActivity(_ result: AIStreamResult) -> [ProviderActivity] {
        var activity: [ProviderActivity] = []
        if !didObserveProviderEventAfterRouting {
            didObserveProviderEventAfterRouting = true
            activity.append(.firstEvent(type: result.type))
        }
        if !didObserveRepoPromptToolAfterRouting,
           result.type == "tool_call",
           let toolName = result.toolName,
           MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(toolName)
        {
            didObserveRepoPromptToolAfterRouting = true
            activity.append(
                .firstRepoPromptTool(
                    name: MCPIntegrationHelper.canonicalRepoPromptToolName(toolName) ?? toolName
                )
            )
        }
        return activity
    }

    func reportProviderActivity(_ activity: [ProviderActivity]) async {
        for item in activity {
            switch item {
            case let .firstEvent(type):
                await reportProgress(.providerStreamActive)
                await activityReporter?(
                    .providerStreamActive,
                    "First discovery provider event received: \(type)"
                )
            case let .firstRepoPromptTool(name):
                await activityReporter?(
                    .providerStreamActive,
                    "First nested RepoPrompt MCP tool request observed: \(name)"
                )
            }
        }
    }

    var isTerminal: Bool {
        terminalOutcome != nil
    }

    var hasDeferredCancellationPending: Bool {
        cancellationState == .deferredUntilFinalContextCommitCompletes
    }

    var isTeardownPending: Bool {
        teardownStartedAt != nil && teardownFinishedAt == nil
    }

    @discardableResult
    func claimFinalContextCommit() -> Bool {
        guard terminalOutcome == nil,
              cancellationState == .none,
              !finalContextCommitClaimed
        else { return false }
        finalContextCommitClaimed = true
        return true
    }

    func requestCancellation(
        deferredSettlementPolicy: ContextBuilderRunCancellationSettlementPolicy
    ) -> ContextBuilderRunCancellationDisposition {
        guard terminalOutcome == nil else { return .terminal }
        guard cancellationState == .none else { return .alreadyRequested }

        if finalContextCommitClaimed {
            cancellationState = .deferredUntilFinalContextCommitCompletes
            deferredCancellationSettlementPolicy = deferredSettlementPolicy
            return .deferredUntilFinalContextCommitCompletes
        }
        cancellationState = .requested
        return .settleImmediately
    }

    func consumeDeferredCancellationAtSafeBoundary() -> ContextBuilderRunCancellationSettlementPolicy? {
        guard terminalOutcome == nil,
              cancellationState == .deferredUntilFinalContextCommitCompletes,
              let deferredCancellationSettlementPolicy
        else { return nil }
        cancellationState = .applied
        return deferredCancellationSettlementPolicy
    }

    @discardableResult
    func claimTerminal(_ outcome: ContextBuilderRunTerminalOutcome) -> Bool {
        guard terminalOutcome == nil else { return false }
        terminalOutcome = outcome
        return true
    }

    func installProvider(_ provider: HeadlessAgentProvider) -> Bool {
        guard terminalOutcome == nil, teardownStartedAt == nil, self.provider == nil else {
            return false
        }
        self.provider = provider
        return true
    }

    func installCommittedTabSnapshot(
        _ snapshot: MCPServerViewModel.ContextBuilderCommittedTabSnapshot
    ) -> Bool {
        guard snapshot.nestedRunID == runID,
              snapshot.identity.tabID == tabID,
              committedTabSnapshot == nil
        else { return false }
        committedTabSnapshot = snapshot
        return true
    }

    func takeContinuation() -> CheckedContinuation<ContextBuilderAgentViewModel.MCPContextBuilderRunCompletion, Error>? {
        defer { continuation = nil }
        return continuation
    }

    func takeConfigurationRestoration() -> (() -> Void)? {
        defer { restoreConfiguration = nil }
        return restoreConfiguration
    }

    func beginTeardown(at date: Date = Date()) -> TeardownPayload? {
        guard teardownStartedAt == nil else { return nil }
        teardownStartedAt = date
        let payload = TeardownPayload(provider: provider, executionTask: executionTask)
        provider = nil
        return payload
    }

    func markProviderDisposalFinished() {
        providerDisposalFinished = true
        finishTeardownIfReady()
    }

    func markExecutionTaskFinished() {
        executionTaskFinished = true
        executionTask = nil
        finishTeardownIfReady()
    }

    func awaitTeardownSettlement() async {
        if teardownFinishedAt != nil { return }
        await withCheckedContinuation { continuation in
            if teardownFinishedAt != nil {
                continuation.resume()
            } else {
                teardownSettlementWaiters.append(continuation)
            }
        }
    }

    private func finishTeardownIfReady() {
        guard providerDisposalFinished, executionTaskFinished, teardownFinishedAt == nil else { return }
        teardownFinishedAt = Date()
        let waiters = teardownSettlementWaiters
        teardownSettlementWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

@MainActor
final class ContextBuilderRunRegistry {
    private var recordsByRunID: [UUID: ContextBuilderRunRecord] = [:]
    private var activeRunIDByTabID: [UUID: UUID] = [:]

    @discardableResult
    func register(_ record: ContextBuilderRunRecord) -> Bool {
        guard recordsByRunID[record.runID] == nil,
              activeRunIDByTabID[record.tabID] == nil
        else {
            return false
        }
        recordsByRunID[record.runID] = record
        activeRunIDByTabID[record.tabID] = record.runID
        return true
    }

    func record(runID: UUID) -> ContextBuilderRunRecord? {
        recordsByRunID[runID]
    }

    func activeRecord(tabID: UUID) -> ContextBuilderRunRecord? {
        guard let runID = activeRunIDByTabID[tabID] else { return nil }
        return recordsByRunID[runID]
    }

    func records(tabID: UUID) -> [ContextBuilderRunRecord] {
        recordsByRunID.values.filter { $0.tabID == tabID }
    }

    func retainedRecordsSnapshot() -> [ContextBuilderRunRecord] {
        Array(recordsByRunID.values)
    }

    func acceptsEvents(from record: ContextBuilderRunRecord, currentSession: ContextBuilderAgentViewModel.TabSession?) -> Bool {
        recordsByRunID[record.runID] === record &&
            activeRunIDByTabID[record.tabID] == record.runID &&
            currentSession === record.session &&
            !record.isTerminal &&
            record.session.activeRunOwnership == record.ownership
    }

    @discardableResult
    func releaseActiveSlot(for record: ContextBuilderRunRecord) -> Bool {
        guard activeRunIDByTabID[record.tabID] == record.runID else { return false }
        activeRunIDByTabID.removeValue(forKey: record.tabID)
        return true
    }

    @discardableResult
    func removeAfterTeardown(_ record: ContextBuilderRunRecord) -> Bool {
        guard recordsByRunID[record.runID] === record,
              record.teardownFinishedAt != nil
        else {
            return false
        }
        recordsByRunID.removeValue(forKey: record.runID)
        return true
    }
}
