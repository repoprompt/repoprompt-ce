import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptRemoteProtocol

// MARK: - Typed remote service boundary

/// A sanitized, immutable workspace record used by remote projections. The
/// adapter deliberately exposes only a repository-root summary, never a raw
/// filesystem path.
struct RemoteWorkspaceRecord: Equatable {
    let workspaceID: UUID
    let name: String
    let repositoryRootSummary: String?
    let isOpen: Bool
    let activeSessionIDs: [UUID]
    let lastActivityAt: Date?
    var supportsPresentationControl = false
}

struct RemoteSessionRecord: Equatable {
    let sessionID: UUID
    let workspaceID: UUID
    let composeTabID: UUID?
    let parentSessionID: UUID?
    let sessionName: String?
    let workflow: String?
    let workflowID: String?
    let runStartedAt: Date?
    var transcriptRevision: UInt64?
    let agent: String?
    let model: String?
    let reasoningEffort: String?
    let configurationControls: RemoteSessionConfigurationControls?
    let runState: RemoteRunState
    let lifecycleStage: String?
    let latestMeaningfulActivity: String?
    let pendingInteraction: RemoteInteractionSummary?
    let worktreeSummary: String?
    let mergeAttention: String?
    let failureSummary: String?
    let lastUpdatedAt: Date
    let isLive: Bool

    init(
        sessionID: UUID,
        workspaceID: UUID,
        composeTabID: UUID?,
        parentSessionID: UUID?,
        sessionName: String?,
        workflow: String?,
        agent: String?,
        model: String?,
        reasoningEffort: String?,
        runState: RemoteRunState,
        lifecycleStage: String?,
        latestMeaningfulActivity: String?,
        pendingInteraction: RemoteInteractionSummary?,
        worktreeSummary: String?,
        mergeAttention: String?,
        failureSummary: String?,
        lastUpdatedAt: Date,
        isLive: Bool,
        workflowID: String? = nil,
        runStartedAt: Date? = nil,
        transcriptRevision: UInt64? = nil,
        configurationControls: RemoteSessionConfigurationControls? = nil
    ) {
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.composeTabID = composeTabID
        self.parentSessionID = parentSessionID
        self.sessionName = sessionName
        self.workflow = workflow
        self.workflowID = workflowID
        self.runStartedAt = runStartedAt
        self.transcriptRevision = transcriptRevision
        self.agent = agent
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.configurationControls = configurationControls
        self.runState = runState
        self.lifecycleStage = lifecycleStage
        self.latestMeaningfulActivity = latestMeaningfulActivity
        self.pendingInteraction = pendingInteraction
        self.worktreeSummary = worktreeSummary
        self.mergeAttention = mergeAttention
        self.failureSummary = failureSummary
        self.lastUpdatedAt = lastUpdatedAt
        self.isLive = isLive
    }
}

struct RemoteCatalogRecord: Equatable {
    let workflows: [RemoteWorkflowDescriptor]
    let agents: [RemoteAgentDescriptor]
    let metadata: RemoteCatalogMetadata?

    init(
        workflows: [RemoteWorkflowDescriptor],
        agents: [RemoteAgentDescriptor],
        metadata: RemoteCatalogMetadata? = nil
    ) {
        self.workflows = workflows
        self.agents = agents
        self.metadata = metadata
    }

    static let empty = Self(workflows: [], agents: [])
}

@MainActor
protocol WorkspaceCatalogService: AnyObject {
    func allSavedWorkspaces() async -> [RemoteWorkspaceRecord]
}

@MainActor
protocol SessionQueryService: AnyObject {
    func remoteSessions() async -> [RemoteSessionRecord]
    func bootstrapRemoteSessions() async -> [RemoteSessionRecord]
}

extension SessionQueryService {
    func bootstrapRemoteSessions() async -> [RemoteSessionRecord] {
        let sessions = await remoteSessions()
        let parents = sessions.reduce(into: [UUID: UUID]()) { result, session in
            result[session.sessionID] = session.parentSessionID
        }
        let roots = Set(sessions.filter(\.isLive).map(\.sessionID))
        let related = RemoteBootstrapSessionGraph.relatedIDs(liveIDs: roots, parentByChild: parents)
        return sessions.filter { related.contains($0.sessionID) }
    }
}

@MainActor
protocol WorkflowCatalogService: AnyObject {
    func remoteCatalog() async -> RemoteCatalogRecord
}

/// Lexicographical comparison equivalent to `lhs.uuidString < rhs.uuidString`
/// without formatting strings or allocating heap memory.
nonisolated func remoteUUIDLexicographicallyPrecedes(_ lhs: UUID, _ rhs: UUID) -> Bool {
    let a = lhs.uuid
    let b = rhs.uuid
    let lhsHi = (UInt64(a.0) << 56) | (UInt64(a.1) << 48) | (UInt64(a.2) << 40) | (UInt64(a.3) << 32)
        | (UInt64(a.4) << 24) | (UInt64(a.5) << 16) | (UInt64(a.6) << 8) | UInt64(a.7)
    let rhsHi = (UInt64(b.0) << 56) | (UInt64(b.1) << 48) | (UInt64(b.2) << 40) | (UInt64(b.3) << 32)
        | (UInt64(b.4) << 24) | (UInt64(b.5) << 16) | (UInt64(b.6) << 8) | UInt64(b.7)
    if lhsHi != rhsHi {
        return lhsHi < rhsHi
    }
    let lhsLo = (UInt64(a.8) << 56) | (UInt64(a.9) << 48) | (UInt64(a.10) << 40) | (UInt64(a.11) << 32)
        | (UInt64(a.12) << 24) | (UInt64(a.13) << 16) | (UInt64(a.14) << 8) | UInt64(a.15)
    let rhsLo = (UInt64(b.8) << 56) | (UInt64(b.9) << 48) | (UInt64(b.10) << 40) | (UInt64(b.11) << 32)
        | (UInt64(b.12) << 24) | (UInt64(b.13) << 16) | (UInt64(b.14) << 8) | UInt64(b.15)
    return lhsLo < rhsLo
}

/// The only production-facing composition point needed by the gateway. It
/// projects authoritative desktop services into the shared wire DTOs and keeps
/// all path/window/provider implementation details out of the protocol layer.
@MainActor
final class RemoteSnapshotBuilder {
    private let workspaceCatalog: any WorkspaceCatalogService
    private let sessionQuery: any SessionQueryService
    private let workflowCatalog: any WorkflowCatalogService

    init(
        workspaceCatalog: any WorkspaceCatalogService,
        sessionQuery: any SessionQueryService,
        workflowCatalog: any WorkflowCatalogService
    ) {
        self.workspaceCatalog = workspaceCatalog
        self.sessionQuery = sessionQuery
        self.workflowCatalog = workflowCatalog
    }

    func build(
        desktop: RemoteDesktopSummary,
        connection: RemoteConnectionSummary,
        authorization: RemoteAuthorizationState,
        eventCursor: UInt64 = 0,
        transcriptRevisionEpoch: UUID? = nil,
        bootstrap: Bool = false
    ) async -> RemoteSnapshot {
        let workspaceRecords = await workspaceCatalog.allSavedWorkspaces()
        let records = if bootstrap {
            await sessionQuery.bootstrapRemoteSessions()
        } else {
            await sessionQuery.remoteSessions()
        }
        let catalog = await workflowCatalog.remoteCatalog()

        if workspaceRecords.count >= 16 || records.count >= 16 {
            return await Task.detached(priority: .userInitiated) {
                Self.assembleSnapshot(
                    desktop: desktop,
                    connection: connection,
                    authorization: authorization,
                    workspaceRecords: workspaceRecords,
                    sessionRecords: records,
                    catalog: catalog,
                    eventCursor: eventCursor,
                    transcriptRevisionEpoch: transcriptRevisionEpoch,
                    bootstrap: bootstrap
                )
            }.value
        }
        return Self.assembleSnapshot(
            desktop: desktop,
            connection: connection,
            authorization: authorization,
            workspaceRecords: workspaceRecords,
            sessionRecords: records,
            catalog: catalog,
            eventCursor: eventCursor,
            transcriptRevisionEpoch: transcriptRevisionEpoch,
            bootstrap: bootstrap
        )
    }

    private nonisolated static func assembleSnapshot(
        desktop: RemoteDesktopSummary,
        connection: RemoteConnectionSummary,
        authorization: RemoteAuthorizationState,
        workspaceRecords: [RemoteWorkspaceRecord],
        sessionRecords: [RemoteSessionRecord],
        catalog: RemoteCatalogRecord,
        eventCursor: UInt64,
        transcriptRevisionEpoch: UUID?,
        bootstrap: Bool
    ) -> RemoteSnapshot {
        let workspaces = workspaceRecords
            .map {
                RemoteWorkspaceSummary(
                    workspaceID: $0.workspaceID.uuidString,
                    name: $0.name,
                    repositoryRootSummary: $0.repositoryRootSummary,
                    isOpen: $0.isOpen,
                    activeSessionIDs: $0.activeSessionIDs,
                    lastActivityAt: $0.lastActivityAt,
                    supportsPresentationControl: $0.supportsPresentationControl
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let projectedIDs = Set(sessionRecords.map(\.sessionID))
        let childIDsByParent = sessionRecords.reduce(into: [UUID: [UUID]]()) { result, record in
            guard let parent = record.parentSessionID else { return }
            result[parent, default: []].append(record.sessionID)
        }
        let sessions = sessionRecords.map {
            let children = childIDsByParent[$0.sessionID, default: []]
            let sortedChildren = children.count > 1
                ? children.sorted(by: remoteUUIDLexicographicallyPrecedes)
                : children
            return RemoteSessionSummary(
                sessionID: $0.sessionID,
                workspaceID: $0.workspaceID.uuidString,
                composeTabID: $0.composeTabID,
                parentSessionID: $0.parentSessionID.flatMap { parentID in
                    !bootstrap || projectedIDs.contains(parentID) ? parentID : nil
                },
                sessionName: $0.sessionName,
                workflow: $0.workflow,
                workflowID: $0.workflowID,
                runStartedAt: $0.runStartedAt,
                transcriptRevision: $0.transcriptRevision,
                agent: $0.agent,
                model: $0.model,
                reasoningEffort: $0.reasoningEffort,
                configurationControls: $0.configurationControls,
                runState: $0.runState,
                lifecycleStage: $0.lifecycleStage,
                latestMeaningfulActivity: $0.latestMeaningfulActivity,
                pendingInteraction: $0.pendingInteraction,
                childSessionIDs: sortedChildren,
                worktreeSummary: $0.worktreeSummary,
                mergeAttention: $0.mergeAttention,
                failureSummary: $0.failureSummary,
                lastUpdatedAt: $0.lastUpdatedAt,
                isLive: $0.isLive
            )
        }
        .sorted { $0.lastUpdatedAt > $1.lastUpdatedAt }

        let attentionItems = sessions.compactMap { session -> RemoteAttentionItem? in
            guard let interaction = session.pendingInteraction else {
                switch session.runState {
                case .failed:
                    return RemoteAttentionItem(id: session.sessionID, kind: .failed, sessionID: session.sessionID, title: "Agent failed", sanitizedPreview: session.failureSummary)
                case .completed:
                    return RemoteAttentionItem(id: session.sessionID, kind: .completed, sessionID: session.sessionID, title: "Agent completed")
                default:
                    return nil
                }
            }
            let kind: RemoteAttentionKind = interaction.kind == .approval ? .approvalRequired : .agentNeedsInput
            return RemoteAttentionItem(
                id: UUID(uuidString: interaction.id) ?? session.sessionID,
                kind: kind,
                sessionID: session.sessionID,
                title: interaction.title ?? (kind == .approvalRequired ? "Approval required" : "Agent needs you"),
                sanitizedPreview: interaction.prompt
            )
        }

        return RemoteSnapshot(
            desktop: desktop,
            connection: connection,
            authorization: authorization,
            workspaces: workspaces,
            sessions: sessions,
            attentionItems: attentionItems,
            workflowCatalog: catalog.workflows,
            agentCatalog: catalog.agents,
            agentCatalogMetadata: catalog.metadata,
            eventCursor: eventCursor,
            transcriptRevisionEpoch: transcriptRevisionEpoch
        )
    }
}

// MARK: - Detached canonical host resolution for Remote surfaces

@MainActor
enum RemoteDetachedCanonicalHostResolver {
    @MainActor
    struct ResolvedWriter {
        let writer: AgentSessionRuntimeStore.Writer
        let host: AgentSessionRuntimeHost

        var sessionID: UUID {
            writer.identity.sessionID
        }

        var workspaceID: UUID {
            writer.identity.workspaceID
        }

        var session: AgentTabSession {
            writer.session
        }

        func readCheck() -> @MainActor () -> Bool {
            let activation = host.workspaceActivation
            let generation = session.bindingTransitionGeneration
            return {
                host.workspaceActivation === activation
                    && session.bindingTransitionGeneration == generation
                    && !session.bindingTransitionInProgress
                    && AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: host)
                    && AgentSessionRuntimeStore.shared.deletionStatus(sessionID) == .live
            }
        }
    }

    enum LookupResult {
        case found(ResolvedWriter)
        case conflicting
        case absent
    }

    static func activeWindows(from windows: [WindowState]?) -> [WindowState] {
        (windows ?? WindowStatesManager.shared.allWindows).filter { !$0.isClosing }
    }

    static func resolvedWriters(windows: [WindowState]? = nil) -> [ResolvedWriter] {
        let store = AgentSessionRuntimeStore.shared
        var candidates: [ResolvedWriter] = []
        var seen: Set<UUID> = []
        for host in store.retainedExecutionHosts {
            guard host.route.identity.kind == .independent,
                  !host.route.isClosing,
                  !host.scope.isRetiring,
                  let activation = host.workspaceActivation,
                  activation.isCurrent,
                  activation.owns(scope: host.scope, route: host.route),
                  !host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
            else { continue }
            for session in host.scope.sessions.values {
                guard let sessionID = session.activeAgentSessionID,
                      !seen.contains(sessionID),
                      case let .unique(writer) = store.resolveWriter(sessionID: sessionID),
                      writer.scope === host.scope,
                      writer.session === session,
                      AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer)
                else { continue }
                seen.insert(sessionID)
                candidates.append(ResolvedWriter(writer: writer, host: host))
            }
        }
        guard !candidates.isEmpty else { return [] }
        let openWindows = activeWindows(from: windows)
        guard !openWindows.isEmpty else { return candidates }
        let census = AgentSessionCarrierResolver.capture(
            windows: openWindows,
            sessionIDs: Set(candidates.map(\.sessionID))
        )
        return candidates.filter { candidate in
            !census.ambiguousSessionIDs.contains(candidate.sessionID)
                && !census.replicatedSessionIDs.contains(candidate.sessionID)
                && census.affectedWorkspaceIDs(for: candidate.sessionID).allSatisfy { $0 == candidate.workspaceID }
        }
    }

    static func resolveWriter(
        sessionID: UUID,
        expectedWorkspaceID: UUID? = nil,
        windows: [WindowState]? = nil
    ) -> LookupResult {
        guard AgentSessionRuntimeStore.shared.deletionStatus(sessionID) == .live else { return .conflicting }
        switch AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID
        ) {
        case .conflicting, .unavailable(.bindingTransition):
            // An outgoing binding may still be installed in the window until the transition commits.
            return .conflicting
        case .unavailable(.absent), .unavailable(.unscopedBinding):
            return .absent
        case let .unique(writer):
            guard AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
                  let host = writer.scope.executableHost
            else { return .absent }
            let openWindows = activeWindows(from: windows)
            if !openWindows.isEmpty {
                let census = AgentSessionCarrierResolver.capture(
                    windows: openWindows,
                    sessionIDs: [sessionID]
                )
                guard !census.ambiguousSessionIDs.contains(sessionID),
                      !census.replicatedSessionIDs.contains(sessionID),
                      census.affectedWorkspaceIDs(for: sessionID).allSatisfy({ $0 == writer.identity.workspaceID })
                else { return .conflicting }
            }
            return .found(ResolvedWriter(writer: writer, host: host))
        }
    }

    static func hasDetachedHosts(windows: [WindowState]? = nil) -> Bool {
        !resolvedWriters(windows: windows).isEmpty
    }

    static func displayName(for resolved: ResolvedWriter, fallback: String? = nil) -> String {
        if let executor = resolved.host.scope.linkExecution,
           let endpoint = executor.agentSessionLinkObserverEndpoint(tabID: resolved.session.tabID),
           let oversightTitle = resolved.host.workspaceActivation?.oversightTitle(for: endpoint),
           !oversightTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return oversightTitle
        }
        let candidate = AgentMCPCanonicalSessionResolver.displayName(for: resolved.writer)
        if candidate != "Agent Session" {
            return candidate
        }
        if let fallback, !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return fallback
        }
        return candidate
    }
}

// MARK: - Existing desktop state adapters

@MainActor
final class WorkspaceManagerRemoteCatalogService: WorkspaceCatalogService {
    private let windows: [WindowState]

    init(windows: [WindowState]) {
        self.windows = windows
    }

    private struct WorkspaceAccumulator {
        let workspaceID: UUID
        let name: String
        var repositoryRootSummary: String?
        var isOpen: Bool
        var activeSessionIDs: Set<UUID>
        var lastActivityAt: Date?
        var supportsPresentationControl: Bool
        var needsSort: Bool
        var orderedSessionIDs: [UUID]
    }

    func allSavedWorkspaces() async -> [RemoteWorkspaceRecord] {
        let nonClosingWindows = windows.filter { !$0.isClosing }
        let openWorkspaceIDs = Set(nonClosingWindows.compactMap(\.workspaceManager.activeWorkspaceID))
        var accumulators: [UUID: WorkspaceAccumulator] = [:]
        for window in nonClosingWindows {
            let manager = window.workspaceManager
            let workspaces = manager.workspaces
            for workspaceIndex in workspaces.indices {
                guard !workspaces[workspaceIndex].isEphemeral else { continue }
                let workspaceID = workspaces[workspaceIndex].id
                let isOpen = openWorkspaceIDs.contains(workspaceID)
                let lastUsed = workspaces[workspaceIndex].lastUsed
                let supportsControl = RemoteWorkspacePresentationController.supportsControl(for: workspaces[workspaceIndex])
                if var existing = accumulators[workspaceID] {
                    if existing.repositoryRootSummary == nil, let firstPath = workspaces[workspaceIndex].repoPaths.first {
                        existing.repositoryRootSummary = URL(fileURLWithPath: firstPath, isDirectory: false).lastPathComponent
                    }
                    existing.isOpen = existing.isOpen || isOpen
                    existing.lastActivityAt = max(existing.lastActivityAt ?? .distantPast, lastUsed)
                    existing.supportsPresentationControl = existing.supportsPresentationControl && supportsControl
                    let tabs = workspaces[workspaceIndex].composeTabs
                    for tabIndex in tabs.indices {
                        if let sessionID = tabs[tabIndex].activeAgentSessionID {
                            existing.activeSessionIDs.insert(sessionID)
                        }
                    }
                    existing.needsSort = true
                    accumulators[workspaceID] = existing
                } else {
                    let rootSummary = workspaces[workspaceIndex].repoPaths.first
                        .map { URL(fileURLWithPath: $0, isDirectory: false).lastPathComponent }
                    let tabs = workspaces[workspaceIndex].composeTabs
                    var ordered: [UUID] = []
                    ordered.reserveCapacity(tabs.count)
                    var unique: Set<UUID> = []
                    unique.reserveCapacity(tabs.count)
                    for tabIndex in tabs.indices {
                        if let sessionID = tabs[tabIndex].activeAgentSessionID {
                            ordered.append(sessionID)
                            unique.insert(sessionID)
                        }
                    }
                    accumulators[workspaceID] = WorkspaceAccumulator(
                        workspaceID: workspaceID,
                        name: workspaces[workspaceIndex].name,
                        repositoryRootSummary: rootSummary,
                        isOpen: isOpen,
                        activeSessionIDs: unique,
                        lastActivityAt: lastUsed,
                        supportsPresentationControl: supportsControl,
                        needsSort: false,
                        orderedSessionIDs: ordered
                    )
                }
            }
        }
        let detachedByWorkspace = Dictionary(
            grouping: RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: nonClosingWindows),
            by: \.workspaceID
        )
        for (workspaceID, writers) in detachedByWorkspace {
            guard let first = writers.first,
                  let activation = first.host.workspaceActivation,
                  let metadata = activation.workspaceLease?.snapshot.document.metadata,
                  !metadata.isEphemeral
            else { continue }
            let detachedActivity = writers
                .map { max($0.session.lastActivityAt, $0.session.activeAgentRunStartedAt ?? .distantPast) }
                .max()
            if var existing = accumulators[workspaceID] {
                for writer in writers {
                    existing.activeSessionIDs.insert(writer.sessionID)
                }
                existing.needsSort = true
                existing.lastActivityAt = max(existing.lastActivityAt ?? .distantPast, detachedActivity ?? .distantPast)
                accumulators[workspaceID] = existing
            } else {
                let name = activation.oversightWorkspaceName ?? metadata.name
                let primaryRoot = activation.oversightPrimaryRoot ?? metadata.repoPaths.first
                let rootSummary = primaryRoot.map { URL(fileURLWithPath: $0, isDirectory: false).lastPathComponent }
                let supportsPresentation = !nonClosingWindows.isEmpty
                    && !metadata.isSystemWorkspace && metadata.consolidatedIntoWorkspaceID == nil
                let unique = Set(writers.map(\.sessionID))
                accumulators[workspaceID] = WorkspaceAccumulator(
                    workspaceID: workspaceID,
                    name: name,
                    repositoryRootSummary: rootSummary,
                    isOpen: false,
                    activeSessionIDs: unique,
                    lastActivityAt: max(metadata.lastUsed, detachedActivity ?? .distantPast),
                    supportsPresentationControl: supportsPresentation,
                    needsSort: true,
                    orderedSessionIDs: []
                )
            }
        }
        var results: [RemoteWorkspaceRecord] = []
        results.reserveCapacity(accumulators.count)
        for accumulator in accumulators.values {
            let activeSessionIDs: [UUID] = if accumulator.needsSort {
                accumulator.activeSessionIDs.sorted(by: remoteUUIDLexicographicallyPrecedes)
            } else {
                accumulator.orderedSessionIDs
            }
            results.append(RemoteWorkspaceRecord(
                workspaceID: accumulator.workspaceID,
                name: accumulator.name,
                repositoryRootSummary: accumulator.repositoryRootSummary,
                isOpen: accumulator.isOpen,
                activeSessionIDs: activeSessionIDs,
                lastActivityAt: accumulator.lastActivityAt,
                supportsPresentationControl: accumulator.supportsPresentationControl
            ))
        }
        return results
    }
}

@MainActor
final class AgentModeRemoteSessionQueryService: SessionQueryService {
    private let contexts: [(agentMode: AgentModeViewModel, workspaceManager: WorkspaceManagerViewModel)]
    private let windows: [WindowState]?
    private let revisionTracker: RemoteTranscriptRevisionTracker?
    private let precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]?
    #if DEBUG
        var test_beforeRevisionBatch: (@MainActor () async -> Void)?
    #endif

    init(
        agentMode: AgentModeViewModel,
        workspaceManager: WorkspaceManagerViewModel,
        windows: [WindowState]? = nil,
        revisionTracker: RemoteTranscriptRevisionTracker? = nil,
        precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]? = nil
    ) {
        contexts = [(agentMode, workspaceManager)]
        self.windows = windows
        self.revisionTracker = revisionTracker
        self.precomputedDiscoveryAgents = precomputedDiscoveryAgents
    }

    init(
        contexts: [(agentMode: AgentModeViewModel, workspaceManager: WorkspaceManagerViewModel)],
        windows: [WindowState]? = nil,
        revisionTracker: RemoteTranscriptRevisionTracker? = nil,
        precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]? = nil
    ) {
        self.contexts = contexts
        self.windows = windows
        self.revisionTracker = revisionTracker
        self.precomputedDiscoveryAgents = precomputedDiscoveryAgents
    }

    func remoteSessions() async -> [RemoteSessionRecord] {
        await remoteSessions(bootstrapIDs: nil)
    }

    func bootstrapRemoteSessions() async -> [RemoteSessionRecord] {
        let presentedLiveIDs = Set(contexts.flatMap {
            $0.agentMode.sessions.values.compactMap(\.activeAgentSessionID)
        })
        let detachedWriters = RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows)
        let liveIDs = presentedLiveIDs.union(detachedWriters.map(\.sessionID))
        guard !liveIDs.isEmpty else { return [] }
        var parents = contexts.reduce(into: [UUID: UUID]()) { result, context in
            for entry in context.agentMode.sessionIndex.values {
                if let parentID = entry.parentSessionID {
                    result[entry.id] = parentID
                }
            }
        }
        for detached in detachedWriters {
            if let parentID = detached.session.parentSessionID {
                parents[detached.sessionID] = parentID
            }
        }
        let related = RemoteBootstrapSessionGraph.relatedIDs(liveIDs: liveIDs, parentByChild: parents)
        return await remoteSessions(bootstrapIDs: related)
    }

    private func remoteSessions(bootstrapIDs: Set<UUID>?) async -> [RemoteSessionRecord] {
        var records: [UUID: RemoteSessionRecord] = [:]
        var observations: [UUID: RemoteTranscriptRevisionTracker.Observation] = [:]
        var ownerChecks: [UUID: (window: Int?, validate: @MainActor () -> Bool)] = [:]
        var duplicateIDs: Set<UUID> = []
        struct IndexStamp: Equatable {
            let revision: UInt64
            let owner: AgentModeViewModel.SessionIndexOwner?
            let workspaceID: UUID?
        }
        @MainActor
        func indexStamp(_ window: Int) -> IndexStamp {
            let context = contexts[window]
            return IndexStamp(
                revision: context.agentMode.sessionIndexStore.rawSessionIndexRevision,
                owner: context.agentMode.sessionIndexOwner,
                workspaceID: context.workspaceManager.activeWorkspaceID
            )
        }
        let stamps = revisionTracker != nil && contexts.count > 1 ? contexts.indices.map { indexStamp($0) } : []
        struct DiscoveryCacheEntry {
            let availability: AgentModelCatalog.AvailabilityContext
            let availableAgents: [AgentProviderKind]
            let codexDynamicModels: [CodexAppServerClient.RemoteModel]
            let discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
            let discoveryLookups: [AgentProviderKind: AgentModeViewModel.RemoteDiscoveryModelLookup]
        }
        var discoveryCache: [DiscoveryCacheEntry] = []
        if let firstAgentMode = contexts.first?.agentMode, let precomputedDiscoveryAgents {
            discoveryCache.append(DiscoveryCacheEntry(
                availability: firstAgentMode.agentAvailabilityContext,
                availableAgents: firstAgentMode.availableAgents,
                codexDynamicModels: firstAgentMode.codexDynamicModels,
                discoveryAgents: precomputedDiscoveryAgents,
                discoveryLookups: AgentModeViewModel.remoteDiscoveryModelLookups(from: precomputedDiscoveryAgents)
            ))
        }
        for (window, context) in contexts.enumerated() {
            let workspaceID = context.agentMode.sessionIndexOwner?.workspaceID
                ?? context.workspaceManager.activeWorkspaceID
            guard let workspaceID else { continue }
            let indexOwner = context.agentMode.sessionIndexOwner
            let index = context.agentMode.sessionIndex
            let entries = if let bootstrapIDs {
                index.values.filter { bootstrapIDs.contains($0.id) }
            } else {
                Array(index.values)
            }
            guard !entries.isEmpty else { continue }
            let availability = context.agentMode.agentAvailabilityContext
            let availableAgents = context.agentMode.availableAgents
            let codexDynamicModels = context.agentMode.codexDynamicModels
            let discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
            let discoveryLookups: [AgentProviderKind: AgentModeViewModel.RemoteDiscoveryModelLookup]
            if let cached = discoveryCache.first(where: {
                $0.availability == availability
                    && $0.availableAgents == availableAgents
                    && $0.codexDynamicModels == codexDynamicModels
            }) {
                discoveryAgents = cached.discoveryAgents
                discoveryLookups = cached.discoveryLookups
            } else {
                let builtAgents = context.agentMode.remoteDiscoveryAgents()
                let builtLookups = AgentModeViewModel.remoteDiscoveryModelLookups(from: builtAgents)
                discoveryCache.append(DiscoveryCacheEntry(
                    availability: availability,
                    availableAgents: availableAgents,
                    codexDynamicModels: codexDynamicModels,
                    discoveryAgents: builtAgents,
                    discoveryLookups: builtLookups
                ))
                discoveryAgents = builtAgents
                discoveryLookups = builtLookups
            }
            for entry in entries {
                let live = Self.matchingLiveSession(
                    entryID: entry.id,
                    tabID: entry.tabID,
                    liveByTabID: context.agentMode.sessions
                )
                let lastUpdatedAt = Self.indexedUpdateTime(for: entry, live: live)
                if let existing = records[entry.id] {
                    duplicateIDs.insert(entry.id)
                    if existing.lastUpdatedAt >= lastUpdatedAt { continue }
                }
                let runState = Self.indexedRunState(for: entry, live: live)
                // The next entry may suspend on disk. Reserve the sequence for
                // this snapshot now, even when its fingerprint is already cached.
                let sessionID = entry.id
                let tabID = entry.tabID
                let savedAt = entry.savedAt
                if let revisionTracker {
                    let ticket = revisionTracker.beginObservation(sessionID: sessionID)
                    let observation: RemoteTranscriptRevisionTracker.Observation?
                    let check: @MainActor () -> Bool
                    // A held binding can still use the saved row. Once a live
                    // owner resumes, it must supply the next snapshot itself.
                    let stillIndexed: @MainActor () -> Bool = {
                        context.agentMode.sessionIndex[sessionID] == entry
                            && Self.matchingLiveSession(
                                entryID: sessionID, tabID: tabID, liveByTabID: context.agentMode.sessions
                            ) == nil
                    }
                    if let live {
                        guard let stillOwned = WindowRemoteReadService.attachedReadCheck(
                            for: live, in: context.agentMode, sessionID: sessionID
                        ) else { continue }
                        check = stillOwned
                        observation = revisionTracker.captureLive(
                            ticket, live: AgentSessionRuntimeStore.readLiveTranscriptState(for: live)
                        )
                    } else if let cached = revisionTracker.captureCachedIndex(ticket, savedAt: savedAt) {
                        observation = cached
                        check = stillIndexed
                    } else if bootstrapIDs == nil, revisionTracker.revision(for: sessionID) != nil,
                              WindowRemoteReadService.canReadUnloadedSession(sessionID),
                              let workspace = context.workspaceManager.workspace(withID: workspaceID),
                              let persisted = try? await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace),
                              persisted.id == sessionID, persisted.workspaceID == nil || persisted.workspaceID == workspaceID
                    {
                        observation = revisionTracker.capturePersisted(
                            ticket, savedAt: persisted.savedAt, transcript: persisted.transcript ?? .empty
                        )
                        check = {
                            guard let current = context.workspaceManager.workspace(withID: workspaceID),
                                  current.customStoragePath == workspace.customStoragePath,
                                  current.registeredStorageRoot == workspace.registeredStorageRoot,
                                  stillIndexed()
                            else { return false }
                            return WindowRemoteReadService.canReadUnloadedSession(sessionID)
                        }
                    } else {
                        observation = nil
                        check = stillIndexed
                    }
                    observations[sessionID] = observation
                    ownerChecks[sessionID] = (window, {
                        !context.workspaceManager.isPreparingForWindowClose
                            && context.agentMode.sessionIndexOwner == indexOwner
                            && (indexOwner?.workspaceID ?? context.workspaceManager.activeWorkspaceID) == workspaceID
                            && context.agentMode.sessionIndex[sessionID]?.tabID == tabID
                            && AgentSessionRuntimeStore.shared.deletionStatus(sessionID) == .live
                            && check()
                    })
                }
                let selectionCapabilities: AgentSessionSelectionCapabilities? = if let live {
                    context.agentMode.mcpSessionSelectionCapabilities(
                        tabID: live.tabID,
                        sessionID: entry.id,
                        discoveryAgents: discoveryAgents,
                        discoveryLookups: discoveryLookups
                    )
                } else if bootstrapIDs == nil {
                    context.agentMode.mcpPersistedSessionSelectionCapabilities(
                        agentRaw: entry.agentKindRaw,
                        modelRaw: entry.agentModelRaw,
                        reasoningEffortRaw: entry.agentReasoningEffortRaw,
                        isMutable: Self.isConfigurationMutable(runState: runState),
                        discoveryAgents: discoveryAgents,
                        discoveryLookups: discoveryLookups
                    )
                } else {
                    nil
                }
                let activity: String? = switch runState {
                case .opening, .working: live?.runningStatusText
                case .waitingForInput: live?.waitingPrompt
                default: nil
                }
                let record = RemoteSessionRecord(
                    sessionID: entry.id,
                    workspaceID: workspaceID,
                    composeTabID: entry.tabID,
                    parentSessionID: entry.parentSessionID,
                    sessionName: entry.name,
                    workflow: live?.originWorkflowDisplayName ?? entry.originWorkflowDisplayName,
                    agent: live?.selectedAgent.rawValue ?? entry.agentKindRaw,
                    model: selectionCapabilities?.resolvedModelRaw ?? entry.agentModelRaw,
                    reasoningEffort: selectionCapabilities?.resolvedReasoningEffortRaw ?? entry.agentReasoningEffortRaw,
                    runState: runState,
                    lifecycleStage: live?.runState.rawValue,
                    latestMeaningfulActivity: activity,
                    pendingInteraction: Self.pendingInteraction(for: live, agentMode: context.agentMode),
                    worktreeSummary: entry.worktreeBindingSummaries.isEmpty ? nil : "Worktree configured",
                    mergeAttention: entry.activeWorktreeMergeSummaries.isEmpty ? nil : "Merge review available",
                    failureSummary: runState == .failed ? "Agent run failed" : nil,
                    lastUpdatedAt: lastUpdatedAt,
                    isLive: live != nil,
                    workflowID: live?.originWorkflowID ?? entry.originWorkflowID,
                    runStartedAt: live?.lastRunStartedAt ?? entry.lastRunStartedAt,
                    transcriptRevision: nil,
                    configurationControls: selectionCapabilities.map(Self.remoteConfigurationControls)
                )
                records[record.sessionID] = record
            }
        }
        // Detached writers take precedence over an index entry for the same session.
        for detached in RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows) {
            let sessionID = detached.sessionID
            if let bootstrapIDs, !bootstrapIDs.contains(sessionID) { continue }
            let session = detached.session
            let runState = Self.mapRunState(session.runState)
            let availability = detached.host.workspaceActivation?.modelAvailability ?? .current
            let discoveryAgents = AgentModeViewModel.remoteDiscoveryAgents(
                availability: availability,
                codexCoordinator: detached.host.codexCoordinator
            )
            let selectionCapabilities = AgentModeViewModel.remoteSessionSelectionCapabilities(
                for: session,
                availability: availability,
                discoveryAgents: discoveryAgents
            )
            guard let liveState = detached.writer.readLiveTranscriptState() else { continue }
            if let revisionTracker {
                let ticket = revisionTracker.beginObservation(sessionID: sessionID)
                observations[sessionID] = revisionTracker.captureLive(ticket, live: liveState)
                ownerChecks[sessionID] = (nil, detached.readCheck())
            }
            let activity: String? = switch runState {
            case .opening, .working: session.runningStatusText
            case .waitingForInput: session.waitingPrompt
            default: nil
            }
            let rawEffort = session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw
                : session.selectedReasoningEffortRaw
            let record = RemoteSessionRecord(
                sessionID: sessionID,
                workspaceID: detached.workspaceID,
                composeTabID: session.tabID,
                parentSessionID: session.hasLoadedPersistedState ? session.parentSessionID : records[sessionID]?.parentSessionID,
                sessionName: RemoteDetachedCanonicalHostResolver.displayName(
                    for: detached,
                    fallback: records[sessionID]?.sessionName
                ),
                workflow: session.originWorkflowDisplayName ?? records[sessionID]?.workflow,
                agent: session.selectedAgent.rawValue,
                model: selectionCapabilities?.resolvedModelRaw ?? session.selectedModelRaw,
                reasoningEffort: selectionCapabilities?.resolvedReasoningEffortRaw ?? rawEffort,
                runState: runState,
                lifecycleStage: session.runState.rawValue,
                latestMeaningfulActivity: activity,
                pendingInteraction: Self.pendingInteraction(for: session, mcpRuntime: detached.host.scope.mcp),
                worktreeSummary: session.worktreeBindings.isEmpty ? nil : "Worktree configured",
                mergeAttention: session.worktreeMergeOperations.activeWorktreeMergeSummaries.isEmpty ? nil : "Merge review available",
                failureSummary: runState == .failed ? "Agent run failed" : nil,
                lastUpdatedAt: max(session.lastActivityAt, session.activeAgentRunStartedAt ?? .distantPast),
                isLive: true,
                workflowID: session.originWorkflowID ?? records[sessionID]?.workflowID,
                runStartedAt: session.lastRunStartedAt ?? records[sessionID]?.runStartedAt,
                transcriptRevision: nil,
                configurationControls: selectionCapabilities.map(Self.remoteConfigurationControls)
            )
            records[sessionID] = record
        }
        if let revisionTracker {
            #if DEBUG
                await test_beforeRevisionBatch?()
            #endif
            let prepared = await revisionTracker.prepare(observations)
            guard !Task.isCancelled else { return [] }
            // An index loaded during projection may introduce a second owner.
            // Only revisit changed indexes, and only compare IDs shared across windows.
            for window in stamps.indices where stamps[window] != indexStamp(window) {
                for id in contexts[window].agentMode.sessionIndex.keys {
                    if let original = ownerChecks[id]?.window, original != window {
                        duplicateIDs.insert(id)
                    }
                }
            }
            // Recheck detached ownership in both directions. A previously saved
            // session may have acquired an independent writer during projection.
            let currentDetachedIDs: Set<UUID> = ownerChecks.isEmpty ? [] : Set(
                RemoteDetachedCanonicalHostResolver.resolvedWriters(windows: windows).map(\.sessionID)
            )
            for (id, owner) in ownerChecks {
                guard owner.validate(), currentDetachedIDs.contains(id) == (owner.window == nil),
                      owner.window == nil || !duplicateIDs.contains(id) || winningWindow(for: id) == owner.window
                else {
                    records[id] = nil
                    continue
                }
                guard let observation = prepared[id] else { continue }
                // Session summaries contain no rows. If a page has advanced this
                // session already, advertise its revision without rolling it back.
                records[id]?.transcriptRevision = revisionTracker.commit(observation) ?? revisionTracker.revision(for: id)
            }
        }
        return Array(records.values)
    }

    /// Only shared IDs need another election. A run can resume in a different
    /// window without changing either index. Keep the first window on ties.
    private func winningWindow(for id: UUID) -> Int? {
        var winner: (window: Int, updatedAt: Date)?
        for (window, context) in contexts.enumerated() {
            let agent = context.agentMode
            guard !context.workspaceManager.isPreparingForWindowClose,
                  agent.sessionIndexOwner?.workspaceID ?? context.workspaceManager.activeWorkspaceID != nil,
                  let entry = agent.sessionIndex[id]
            else { continue }
            let live = Self.matchingLiveSession(entryID: id, tabID: entry.tabID, liveByTabID: agent.sessions)
            let updatedAt = Self.indexedUpdateTime(for: entry, live: live)
            if let winner, winner.updatedAt >= updatedAt { continue }
            winner = (window, updatedAt)
        }
        return winner?.window
    }

    static func indexedRunState(for entry: AgentSessionIndexEntry, live: AgentModeViewModel.TabSession?) -> RemoteRunState {
        live.map { mapRunState($0.runState) } ?? mapPersistedRunState(entry.lastRunStateRaw)
    }

    static func indexedUpdateTime(for entry: AgentSessionIndexEntry, live: AgentModeViewModel.TabSession?) -> Date {
        max(entry.savedAt, live?.activeAgentRunStartedAt ?? .distantPast)
    }

    static func matchingLiveSession(
        entryID: UUID,
        tabID: UUID,
        liveByTabID: [UUID: AgentModeViewModel.TabSession]
    ) -> AgentModeViewModel.TabSession? {
        guard let live = liveByTabID[tabID], live.activeAgentSessionID == entryID,
              canSupplyIndexedState(live, sessionID: entryID)
        else { return nil }
        return live
    }

    static func canSupplyIndexedState(_ live: AgentModeViewModel.TabSession, sessionID: UUID) -> Bool {
        !live.bindingTransitionInProgress && AgentSessionRuntimeStore.shared.deletionStatus(sessionID) == .live
    }

    static func mapRunState(_ state: AgentSessionRunState) -> RemoteRunState {
        switch state {
        case .idle: .idle
        case .running: .working
        case .waitingForUser, .waitingForQuestion, .waitingForApproval: .waitingForInput
        case .completed: .completed
        case .cancelled: .cancelled
        case .failed: .failed
        }
    }

    static func isConfigurationMutable(runState: RemoteRunState) -> Bool {
        switch runState {
        case .opening, .working, .waitingForInput:
            false
        case .idle, .blocked, .completed, .failed, .cancelled:
            true
        }
    }

    static func mapPersistedRunState(_ rawValue: String?) -> RemoteRunState {
        mapRunState(rawValue.flatMap(AgentSessionRunState.init(rawValue:)) ?? .idle)
    }

    static func remoteConfigurationControls(
        _ capabilities: AgentSessionSelectionCapabilities
    ) -> RemoteSessionConfigurationControls {
        RemoteSessionConfigurationControls(
            agent: RemoteSelectionControl(
                isMutable: capabilities.isMutable && capabilities.allowedAgentRawValues.count > 1,
                allowedValueIDs: capabilities.allowedAgentRawValues,
                unavailableReason: capabilities.agentUnavailableReason
            ),
            model: RemoteSelectionControl(
                isMutable: capabilities.isMutable && !capabilities.allowedModelRawValues.isEmpty,
                allowedValueIDs: capabilities.allowedModelRawValues,
                unavailableReason: capabilities.selectionUnavailableReason
            ),
            reasoningEffort: RemoteSelectionControl(
                isMutable: capabilities.isMutable && !capabilities.allowedReasoningEffortRawValues.isEmpty,
                allowedValueIDs: capabilities.allowedReasoningEffortRawValues,
                unavailableReason: capabilities.selectionUnavailableReason
            )
        )
    }

    private static func pendingInteraction(
        for session: AgentModeViewModel.TabSession?,
        agentMode: AgentModeViewModel
    ) -> RemoteInteractionSummary? {
        pendingInteraction(for: session, mcpRuntime: agentMode.mcpRuntime)
    }

    static func pendingInteraction(
        for session: AgentModeViewModel.TabSession?,
        mcpRuntime: AgentSessionMCPRuntime
    ) -> RemoteInteractionSummary? {
        guard let session else { return nil }
        return projectInteraction(
            mcpRuntime.mcpPendingInteraction(for: session),
            createdAt: session.lastActivityAt,
            supportsPlainApproval: session.pendingApproval?.supportsPlainApprove ?? true,
            macOnlyApprovalID: session.pendingWorktreeMergeReview?.id ?? session.pendingPermissionsRequest?.id,
            requiresLocalUserInput: session.pendingUserInputRequest?.questions.contains(where: \.isLegacyMCPToolApproval) == true
        )
    }

    static func projectInteraction(
        _ interaction: AgentRunMCPSnapshot.Interaction?,
        createdAt: Date,
        supportsPlainApproval: Bool = true,
        macOnlyApprovalID: UUID? = nil,
        requiresLocalUserInput: Bool = false
    ) -> RemoteInteractionSummary? {
        guard let interaction, interaction.kind != .instruction else { return nil }
        let isApproval = interaction.kind == .approval || interaction.kind == .hookApproval
        let isSecret = interaction.fields.contains { $0.isSecret == true }
        let isAskUser = interaction.kind == .question
        let isUserInput = interaction.kind == .userInput
        let unavailableReason: String? = if interaction.id == macOnlyApprovalID {
            "Review this decision on your Mac."
        } else if interaction.kind == .hookApproval {
            "Review hook trust and discovery on your Mac."
        } else if interaction.kind == .mcpElicitation {
            "Review the MCP request on your Mac."
        } else if isApproval, !supportsPlainApproval {
            "This request needs a specific approval option. Review it on your Mac."
        } else if isUserInput, requiresLocalUserInput {
            "Review this tool approval on your Mac."
        } else {
            nil
        }
        let details = interaction.details.map { "\($0.label): \($0.value)" }
        let prompt = unavailableReason == nil
            ? ([interaction.prompt ?? interaction.fields.first?.prompt].compactMap(\.self) + details).joined(separator: "\n\n")
            : nil
        let questionnaire: RemoteQuestionnaire? = if unavailableReason == nil,
                                                     isAskUser || isUserInput,
                                                     !interaction.fields.isEmpty
        {
            RemoteQuestionnaire(context: interaction.context, questions: interaction.fields.map { field in
                var options = field.options.map {
                    RemoteQuestionField.Option(label: $0.label, description: $0.description)
                }
                if isUserInput, field.allowsOther == true, !options.isEmpty {
                    options.append(.init(label: AgentRequestUserInputQuestion.otherOptionLabel))
                }
                return RemoteQuestionField(
                    id: field.id, header: field.header, prompt: field.prompt, context: field.context,
                    options: options, isSecret: field.isSecret == true,
                    allowsMultiple: field.allowsMultiple == true,
                    allowsCustom: isUserInput || field.allowsCustom == true,
                    allowsNote: isUserInput && !options.isEmpty, allowsSkip: isAskUser
                )
            })
        } else {
            nil
        }
        return RemoteInteractionSummary(
            id: interaction.id.uuidString,
            kind: isApproval ? .approval : (isSecret ? .secretInput : .question),
            title: unavailableReason == nil ? interaction.title : "Review on your Mac",
            prompt: prompt?.isEmpty == false ? prompt : nil,
            requiresSecureEntry: isSecret,
            responseUnavailableReason: unavailableReason,
            createdAt: createdAt,
            questionnaire: questionnaire
        )
    }
}

@MainActor
final class StaticRemoteCatalogService: WorkflowCatalogService {
    var catalog: RemoteCatalogRecord

    init(catalog: RemoteCatalogRecord = .empty) {
        self.catalog = catalog
    }

    func remoteCatalog() async -> RemoteCatalogRecord {
        catalog
    }
}

/// Projects the desktop's live workflow and provider stores into the compact
/// catalog used by mobile. The catalog contains identifiers and display
/// metadata only; templates, credentials, and provider configuration remain
/// on the Mac.
@MainActor
final class DesktopRemoteCatalogService: WorkflowCatalogService {
    private let agentModes: [AgentModeViewModel]
    private let precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]?

    init(
        agentModes: [AgentModeViewModel] = [],
        precomputedDiscoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]? = nil
    ) {
        self.agentModes = agentModes
        self.precomputedDiscoveryAgents = precomputedDiscoveryAgents
    }

    static func workflowDescriptors(
        workflows: [AgentWorkflowDefinition],
        featuredWorkflowIDs: [String]
    ) -> [RemoteWorkflowDescriptor] {
        let featuredRankByID = featuredWorkflowIDs.enumerated().reduce(into: [String: Int]()) { ranks, entry in
            if ranks[entry.element] == nil {
                ranks[entry.element] = entry.offset
            }
        }
        return workflows.map {
            RemoteWorkflowDescriptor(
                id: $0.id,
                displayName: $0.displayName,
                isBuiltIn: $0.isBuiltIn,
                requiredAuthority: .control,
                iconName: $0.iconName,
                accentColorHex: $0.accentColorHex,
                descriptionText: $0.descriptionText,
                featuredRank: featuredRankByID[$0.id]
            )
        }
    }

    func remoteCatalog() async -> RemoteCatalogRecord {
        let store = AgentWorkflowStore.shared
        await store.waitForRefresh()
        let workflows = Self.workflowDescriptors(
            workflows: store.allWorkflows.filter { AgentWorkflowAvailability.current($0) == .available },
            featuredWorkflowIDs: store.featuredWorkflowIDs
        )

        if let source = agentModes.first {
            let discoveryAgents = precomputedDiscoveryAgents ?? source.remoteDiscoveryAgents()
            let persistedDefault = source.remoteDefaultSelection(discoveryAgents: discoveryAgents)
            let preferredDefault = RemoteAgentSelection(
                agentID: persistedDefault.agentRaw,
                modelID: persistedDefault.modelRaw,
                reasoningEffort: persistedDefault.reasoningEffortRaw
            )
            let agents = Self.buildAgentDescriptors(
                availableAgents: source.availableAgents,
                discoveryForAgent: { discoveryAgents[$0] }
            )
            let resolvedDefault = Self.resolvedDefaultSelection(
                preferredDefault,
                agents: agents
            )
            let toolState = source.remoteCodexToolBinding()
            let toolsAreMutable = agentModes.allSatisfy { $0.remoteCodexToolBinding().isMutable }
                && !WindowRemoteAgentControlService.hasActiveRetainedCodexRun()
            let toolCatalog = Self.toolCatalog(
                binding: toolState.binding,
                isMutable: toolsAreMutable
            )
            let metadata = RemoteCatalogMetadata(
                defaultAgentID: resolvedDefault?.agentID,
                defaultSelection: resolvedDefault,
                toolCatalog: toolCatalog,
                supportsStartSelection: true,
                supportsSessionConfiguration: true,
                supportsAttachments: true,
                supportsWorkspaceVoice: true
            )
            return RemoteCatalogRecord(workflows: workflows, agents: agents, metadata: metadata)
        }
        guard let detachedHost = RemoteDetachedCanonicalHostResolver.resolvedWriters().first?.host else {
            return RemoteCatalogRecord(workflows: workflows, agents: [])
        }
        let availability = detachedHost.workspaceActivation?.modelAvailability ?? .current
        let persistedDefault = AgentModeViewModel.remoteDefaultSelection(
            availability: availability,
            codexCoordinator: detachedHost.codexCoordinator
        )
        let preferredDefault = RemoteAgentSelection(
            agentID: persistedDefault.agentRaw,
            modelID: persistedDefault.modelRaw,
            reasoningEffort: persistedDefault.reasoningEffortRaw
        )
        let agents = Self.buildAgentDescriptors(
            availableAgents: AgentModelCatalog.selectableAgents(availability: availability),
            discoveryForAgent: {
                AgentModeViewModel.remoteSelectableDiscoveryAgent(
                    for: $0,
                    availability: availability,
                    codexCoordinator: detachedHost.codexCoordinator
                )
            }
        )
        let resolvedDefault = Self.resolvedDefaultSelection(preferredDefault, agents: agents)
        let toolBinding = detachedHost.providerBindingService.topLevelSettingsControlsBinding(providerID: .codex)
        let toolCatalog = Self.toolCatalog(binding: toolBinding, isMutable: false)
        let metadata = RemoteCatalogMetadata(
            defaultAgentID: resolvedDefault?.agentID,
            defaultSelection: resolvedDefault,
            toolCatalog: toolCatalog,
            supportsStartSelection: true,
            supportsSessionConfiguration: true,
            supportsAttachments: true,
            supportsWorkspaceVoice: true
        )
        return RemoteCatalogRecord(workflows: workflows, agents: agents, metadata: metadata)
    }

    private static func buildAgentDescriptors(
        availableAgents: [AgentProviderKind],
        discoveryForAgent: (AgentProviderKind) -> AgentModelCatalog.DiscoveryAgent?
    ) -> [RemoteAgentDescriptor] {
        availableAgents.compactMap { agent -> RemoteAgentDescriptor? in
            guard let discovery = discoveryForAgent(agent) else { return nil }
            let models = discovery.models.map { model in
                RemoteModelDescriptor(
                    id: model.id,
                    displayName: model.name,
                    isAvailable: model.available,
                    reasoningEfforts: model.remoteReasoningEfforts(for: agent),
                    defaultReasoningEffortID: model.remoteDefaultReasoningEffort(for: agent)
                )
            }
            guard !models.isEmpty else { return nil }
            let defaultModelID = discovery.models.first { model in
                model.id.caseInsensitiveCompare(discovery.defaults.modelRaw ?? "") == .orderedSame
                    || model.startTargets.contains(where: \.isDefault)
            }?.id ?? models.first(where: \.isAvailable)?.id
            return RemoteAgentDescriptor(
                id: agent.rawValue,
                displayName: agent.displayName,
                models: models.map(\.id),
                isAvailable: true,
                modelDescriptors: models,
                defaultModelID: defaultModelID
            )
        }
    }

    static func resolvedDefaultSelection(
        _ preferred: RemoteAgentSelection,
        agents: [RemoteAgentDescriptor]
    ) -> RemoteAgentSelection? {
        guard let agent = agents.first(where: {
            $0.id.caseInsensitiveCompare(preferred.agentID) == .orderedSame && $0.isAvailable
        }) ?? agents.first(where: \.isAvailable) else { return nil }
        let modelIDs = agent.modelDescriptors?.map(\.id) ?? agent.models
        let isPreferredAgent = agent.id.caseInsensitiveCompare(preferred.agentID) == .orderedSame
        let requestedModel = isPreferredAgent ? modelIDs.first {
            $0.caseInsensitiveCompare(preferred.modelID) == .orderedSame
        } : nil
        let resolvedModelID = requestedModel ?? agent.defaultModelID.flatMap { fallback in
            modelIDs.first(where: { $0.caseInsensitiveCompare(fallback) == .orderedSame })
        }
        guard let resolvedModelID else { return nil }
        let model = agent.modelDescriptors?.first { $0.id == resolvedModelID }
        let preferredEffort = requestedModel.flatMap { _ in
            model?.reasoningEfforts.first { $0.id == preferred.reasoningEffort }?.id
        }
        return RemoteAgentSelection(
            agentID: agent.id,
            modelID: resolvedModelID,
            reasoningEffort: preferredEffort ?? model?.defaultReasoningEffortID
        )
    }

    static func toolCatalog(
        binding: AgentProviderControlsBinding,
        isMutable: Bool
    ) -> RemoteToolCatalog? {
        binding.codexTools.map { tools in
            var settings = [
                RemoteToolSettingDescriptor(id: "bash", displayName: "Bash", category: "tools", isEnabled: tools.bashToolEnabled),
                RemoteToolSettingDescriptor(id: "search", displayName: "Search", category: "tools", isEnabled: tools.searchToolEnabled),
                RemoteToolSettingDescriptor(id: "goals", displayName: "Goals", category: "tools", isEnabled: tools.goalSupportEnabled),
                RemoteToolSettingDescriptor(id: "reasoning_summaries", displayName: "Reasoning Summaries", category: "tools", isEnabled: tools.reasoningSummariesEnabled)
            ]
            settings += tools.mcpServerEntries.map { entry in
                let required = entry.normalizedName.caseInsensitiveCompare(MCPIntegrationHelper.repoPromptMCPServerName) == .orderedSame
                let key = entry.normalizedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return RemoteToolSettingDescriptor(
                    id: "mcp:\(entry.normalizedName)",
                    displayName: entry.normalizedName,
                    category: "mcp_servers",
                    isEnabled: required || (tools.mcpServerStatesByNormalizedName[key] ?? false),
                    isMutable: isMutable && !required,
                    isRequired: required
                )
            }
            return RemoteToolCatalog(
                providerID: AgentProviderKind.codexExec.rawValue,
                revision: binding.revision,
                settings: settings,
                isMutable: isMutable,
                unavailableReason: isMutable ? nil : "Tool controls are locked during an active Codex run."
            )
        }
    }
}

extension AgentModelCatalog.DiscoveryModel {
    func remoteReasoningEfforts(for agent: AgentProviderKind) -> [RemoteReasoningEffortDescriptor] {
        if agent == .codexExec {
            return supportedReasoningEfforts.map { .init(id: $0.rawValue, displayName: $0.displayName) }
        }
        if agent.usesClaudeNativeRuntime {
            return AgentModelCatalog.supportedClaudeEfforts(forSelectedModelRaw: id, agentKind: agent)
                .map { .init(id: $0.rawValue, displayName: $0.displayName) }
        }
        return []
    }

    func remoteDefaultReasoningEffort(for agent: AgentProviderKind) -> String? {
        guard agent == .codexExec else { return nil }
        let allowed = supportedReasoningEfforts
        if let defaultReasoningEffort, allowed.contains(defaultReasoningEffort) {
            return defaultReasoningEffort.rawValue
        }
        return (allowed.contains(.medium) ? .medium : allowed.first)?.rawValue
    }
}
