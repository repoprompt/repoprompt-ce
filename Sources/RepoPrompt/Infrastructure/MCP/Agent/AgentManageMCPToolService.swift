import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore

@MainActor
struct AgentManageMCPToolService {
    typealias RequestMetadata = MCPRequestMetadata

    static let maxCleanupSessionIDs = 256

    #if DEBUG
        @TaskLocal static var beforeArchiveHeaderReadForTesting: (@MainActor @Sendable (UUID) async throws -> Void)?
    #endif

    struct CleanupDependencies {
        let loadPersistedMetadata: @MainActor (_ sessionID: UUID, _ workspace: WorkspaceModel) async throws -> AgentSessionMeta?
        let loadPersistedSession: @MainActor (_ sessionID: UUID, _ workspace: WorkspaceModel) async throws -> AgentSession?
        let deleteOpenSession: @MainActor (
            _ viewModel: AgentModeViewModel,
            _ tabID: UUID,
            _ workspace: WorkspaceModel
        ) async throws -> ProviderConversationCleanupOutcome?
        let deletePersistedSession: @MainActor (_ sessionID: UUID, _ workspace: WorkspaceModel) async throws -> Void
        let finalizePersistedReferences: @MainActor (
            _ viewModel: AgentModeViewModel,
            _ sessionID: UUID,
            _ workspaceID: UUID
        ) async -> Int
        let checkCancellation: @MainActor () throws -> Void

        static let live = CleanupDependencies(
            loadPersistedMetadata: { sessionID, workspace in
                try await AgentSessionDataService.shared
                    .metadataRecordForSessionID(sessionID, for: workspace)?
                    .agentSessionMeta()
            },
            loadPersistedSession: { sessionID, workspace in
                try await AgentSessionDataService.shared.loadAgentSession(id: sessionID, for: workspace)
            },
            deleteOpenSession: { viewModel, tabID, workspace in
                try await viewModel.deleteSession(tabID: tabID, workspace: workspace)
            },
            deletePersistedSession: { sessionID, workspace in
                try await AgentSessionDataService.shared.deleteAgentSession(id: sessionID, for: workspace)
            },
            finalizePersistedReferences: { viewModel, sessionID, workspaceID in
                let result = await viewModel.finalizeDeletedAgentSessionReferences(
                    sessionID: sessionID,
                    workspaceID: workspaceID,
                    knownTabIDs: [],
                    reason: "agent_manage.cleanup_sessions"
                )
                return result.affectedTabIDs.count
            },
            checkCancellation: {
                try Task.checkCancellation()
            }
        )
    }

    let toolName: String
    let perfRecorder: any AgentModePerfRecording
    let captureRequestMetadata: () async -> MCPRequestMetadata
    let requireTargetWindow: () throws -> WindowState
    let resolveSpawnSourceTabID: (_ metadata: MCPRequestMetadata) async -> UUID?
    let resolveSpawnParentSessionID: (_ metadata: MCPRequestMetadata, _ targetWindow: WindowState) async -> UUID?
    let bindCurrentRequestToTab: (_ tabID: UUID, _ metadata: MCPRequestMetadata) async throws -> Void
    let restrictDiscoveryToRoleLabels: @MainActor (_ workspaceID: UUID?) -> Bool
    let cleanupDependencies: CleanupDependencies
    /// One-shot demand-scoped OpenCode observation source for explicit model-parameter
    /// resolution. Defaults to the live polling service; tests inject a scripted provider via the
    /// initializer to capture the resolved workspace directly (no live ACP process, no mutable
    /// global).
    let openCodeOneShotObservationProvider: AgentMCPModelParameterSupport.OneShotObservationProvider
    #if DEBUG
        var test_resumeSetupBoundary: (@MainActor (_ afterActivation: Bool) async -> Void)?
        var testAfterTargetResolution: ((AgentModeViewModel.MCPSessionTarget) async -> Void)?
        var testAfterListMetadata: (@MainActor () async -> Void)?
    #endif

    init(
        toolName: String,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        captureRequestMetadata: @escaping () async -> MCPRequestMetadata,
        requireTargetWindow: @escaping () throws -> WindowState,
        resolveSpawnSourceTabID: @escaping (_ metadata: MCPRequestMetadata) async -> UUID?,
        resolveSpawnParentSessionID: @escaping (_ metadata: MCPRequestMetadata, _ targetWindow: WindowState) async -> UUID?,
        bindCurrentRequestToTab: @escaping (_ tabID: UUID, _ metadata: MCPRequestMetadata) async throws -> Void,
        restrictDiscoveryToRoleLabels: @escaping @MainActor (_ workspaceID: UUID?) -> Bool = { workspaceID in
            GlobalSettingsStore.shared.effectiveAgentModelsProfile(workspaceID: workspaceID).restrictMCPAgentDiscoveryToRoleLabels
        },
        cleanupDependencies: CleanupDependencies = .live,
        openCodeOneShotObservationProvider: @escaping AgentMCPModelParameterSupport.OneShotObservationProvider = AgentMCPModelParameterSupport.liveOneShotObservationProvider
    ) {
        self.toolName = toolName
        self.perfRecorder = perfRecorder
        self.captureRequestMetadata = captureRequestMetadata
        self.requireTargetWindow = requireTargetWindow
        self.resolveSpawnSourceTabID = resolveSpawnSourceTabID
        self.resolveSpawnParentSessionID = resolveSpawnParentSessionID
        self.bindCurrentRequestToTab = bindCurrentRequestToTab
        self.restrictDiscoveryToRoleLabels = restrictDiscoveryToRoleLabels
        self.cleanupDependencies = cleanupDependencies
        self.openCodeOneShotObservationProvider = openCodeOneShotObservationProvider
    }

    private struct HandoffSessionInfo {
        let sessionID: UUID
        let parentSessionID: UUID?
        let name: String
        let transcript: AgentTranscript
        let sourceTabID: UUID?
        let sourceTabName: String
        let sourceAgentName: String
        let sourceModelName: String
        let isLive: Bool
    }

    private struct CleanupSessionCandidate {
        let sessionID: UUID
        let name: String
        let tabID: UUID?
        let isLive: Bool
        let isMCPOriginated: Bool
        let runStateRaw: String?
        let isEffectivelyActive: Bool
    }

    /// Common execution-time gate for every target-bearing `agent_manage` operation.
    ///
    /// Non-Agent administrative callers retain their existing explicitly routed authority; an
    /// Agent-origin caller may only reach a session it directly spawned. An oversight grant is never a
    /// valid basis here.
    private func operationCaller(
        metadata: MCPRequestMetadata,
        targetWindow: WindowState
    ) async -> DomainAgentSessionCallerIdentity {
        await AgentSessionTargetOperationGuard.resolveCaller(
            metadata: metadata,
            targetWindow: targetWindow,
            resolveSpawnParentSessionID: resolveSpawnParentSessionID
        )
    }

    /// Authorizes one caller-supplied session reference **before** any target-side work happens.
    ///
    /// Resolution here is deliberately minimal. `agent_manage` references are canonical UUIDs, so the
    /// canonical session ID is simply the parsed reference, and provenance comes from already-loaded
    /// live state, the workspace session index, or the persisted *metadata* record. None of those
    /// hydrates a session or reads a transcript, so a caller that is about to be denied never causes
    /// the target to load and never sees a target-specific error.
    ///
    /// A non-UUID reference is denied with the identical wording, keeping malformed, nonexistent, and
    /// unauthorized references indistinguishable.
    private func authorizeSessionReference(
        operation: DomainAgentSessionTargetOperation,
        reference: String,
        metadata: MCPRequestMetadata,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel,
        workspace: WorkspaceModel
    ) async throws {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sessionID = UUID(uuidString: trimmed) else {
            throw AgentSessionTargetOperationGuard.denialError(reference: reference)
        }
        try await AgentSessionTargetOperationGuard.require(
            operation: operation,
            caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
            sessionID: sessionID,
            reference: reference,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
    }

    func execute(args: [String: Value]) async throws -> Value {
        let op = normalizedString(args["op"])?.lowercased() ?? "list_sessions"
        switch op {
        case "list_agents":
            return try await executeListAgents(args: args)
        case "list_sessions":
            return try await executeListSessions(args: args)
        case "get_log":
            return try await executeGetLog(args: args)
        case "extract_handoff", "handoff":
            return try await executeExtractHandoff(args: args)
        case "create_session":
            return try await executeCreateSession(args: args)
        case "resume_session":
            return try await executeResumeSession(args: args)
        case "list_workflows":
            return Self.listWorkflows(AgentWorkflowStore.shared.allWorkflows, disabledToolNames: ToolAvailabilityStore.shared.effectiveDisabledTools)
        case "stop_session":
            return try await executeStopSession(args: args)
        case "cleanup_sessions":
            return try await executeCleanupSessions(args: args)
        case "cleanup_subagents":
            return try await executeCleanupSubagents(args: args, dispatchedAt: ContinuousClock().now)
        case "list_pinned_sessions":
            return try await executeListPinnedSessions()
        case "set_session_pin":
            return try await executeSetSessionPin(args: args)
        case "reorder_pinned_sessions":
            return try await executeReorderPinnedSessions(args: args)
        default:
            throw MCPError.invalidParams("Unsupported agent_manage op '\(op)'. Use list_agents, list_sessions, get_log, extract_handoff, create_session, resume_session, stop_session, cleanup_sessions, list_pinned_sessions, set_session_pin, reorder_pinned_sessions, or list_workflows.")
        }
    }

    private struct OwnedSubagentCarrier: Equatable {
        let windowID: Int
        let tabID: UUID
        let stashID: UUID?
        let lifecycle: AgentSessionLifecycleAuthority.Identity?
    }

    private static func cleanupRunIsActive(sessionID: UUID) async -> Bool {
        guard let registration = await AgentRunSessionStore.currentRegistration(for: sessionID) else { return false }
        guard let snapshot = await AgentRunSessionStore.snapshot(for: registration) else { return true }
        return !snapshot.status.isTerminal || snapshot.interaction != nil
    }

    private static func writerBlocksCleanup(_ writer: AgentSessionRuntimeStore.Writer?) -> Bool {
        guard let writer else { return false }
        // A dedicated host still owns its control and workspace resources after its run ends.
        // The window cleanup path cannot settle that owner; wait for its normal drain or handoff.
        return writer.session.blocksOwnedSubagentCleanup
            || writer.session.selfCompactState.blocksOverseerDelivery
            || writer.scope.linkExecution?.hasPendingSelfCompactEffects(for: writer.session) == true
            || writer.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID == writer.identity.sessionID
    }

    private static func cleanupTabHasActiveWork(_ carrier: OwnedSubagentCarrier?, windows: [WindowState]) -> Bool {
        guard let carrier, let window = windows.first(where: { $0.windowID == carrier.windowID }) else { return false }
        return window.contextBuilderAgentViewModel.hasActiveWork(forTabID: carrier.tabID)
            || window.oracleViewModel.hasActiveWork(forTabID: carrier.tabID)
    }

    private static func cleanupLocallyActive(
        _ id: UUID, workspaceID: UUID, carrier: OwnedSubagentCarrier?, windows: [WindowState]
    ) -> Bool {
        !OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(id)
            || writerBlocksCleanup(try? cleanupWriter(id, workspaceID: workspaceID))
            || cleanupTabHasActiveWork(carrier, windows: windows)
    }

    private static func cleanupWriter(
        _ id: UUID, workspaceID: UUID
    ) throws -> AgentSessionRuntimeStore.Writer? {
        let store = AgentSessionRuntimeStore.shared
        guard !store.hasRetiringWriter(sessionID: id) else { throw AgentSessionDestructiveCommitRefused() }
        switch store.resolveWriter(workspaceID: workspaceID, sessionID: id) {
        case let .unique(writer): return writer
        case .unavailable(.absent): return nil
        case .conflicting, .unavailable: throw AgentSessionDestructiveCommitRefused()
        }
    }

    private static func cleanupCarrier(
        _ id: UUID, in census: AgentSessionCarrierResolver.Snapshot, workspaceID: UUID
    ) throws -> OwnedSubagentCarrier? {
        guard !census.ambiguousSessionIDs.contains(id), !census.replicatedSessionIDs.contains(id),
              !census.placementConflictSessionIDs.contains(id),
              census.affectedWorkspaceIDs(for: id).allSatisfy({ $0 == workspaceID })
        else { throw AgentSessionDestructiveCommitRefused() }
        guard let location = census.uniqueLocations[id] else { return nil }
        guard location.workspaceID == workspaceID, location.tab.activeAgentSessionID == id else {
            throw AgentSessionDestructiveCommitRefused()
        }
        return OwnedSubagentCarrier(
            windowID: location.window.windowID, tabID: location.tab.id, stashID: location.stashedTabID,
            lifecycle: location.window.agentModeViewModel.agentSessionLifecycleIdentity(tabID: location.tab.id, expectedSessionID: id)
        )
    }

    private func executeCleanupSubagents(args: [String: Value], dispatchedAt: ContinuousClock.Instant) async throws -> Value {
        guard Set(args.keys).isSubset(of: ["op", "action", "limit"]),
              let action = args["action"]?.stringValue, action == "delete" || action == "archive",
              args["limit"] == nil || args["limit"]?.intValue != nil,
              (1 ... Self.maxCleanupSessionIDs).contains(args["limit"]?.intValue ?? 100)
        else { throw MCPError.invalidParams("cleanup_subagents requires action delete or archive and accepts only limit 1–256.") }
        let limit = args["limit"]?.intValue ?? 100
        let clock = ContinuousClock()
        let deadline = dispatchedAt.advanced(by: .seconds(20))
        let metadata = await captureRequestMetadata()
        let window = try requireTargetWindow()
        guard case let .agentSession(ownerID) = await operationCaller(metadata: metadata, targetWindow: window),
              let sourceTabID = await resolveSpawnSourceTabID(metadata),
              let workspace = window.workspaceManager.activeWorkspace, !window.isClosing,
              let endpoint = window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: sourceTabID),
              endpoint.sessionID == ownerID, endpoint.workspaceID == workspace.id
        else { throw MCPError.invalidParams("cleanup_subagents requires an active routed Agent Mode session.") }
        let workspaceID = workspace.id
        let data = AgentSessionDataService.shared
        let ids = try await data.ownedSubagentCensus(ownerID: ownerID, workspace: workspace, checkBudget: {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw MCPError.internalError("cleanup_subagents census did not complete before the deadline.") }
        })
        let visibleWindows = WindowStatesManager.shared.allWindows.filter { !$0.isClosing }
        let census = AgentSessionCarrierResolver.capture(windows: visibleWindows, sessionIDs: Set(ids))
        var carriers: [UUID: OwnedSubagentCarrier] = [:]
        var writers: [UUID: AgentSessionRuntimeStore.WriterIdentity] = [:]
        var actionable: [UUID] = []
        var refused = Set<UUID>()
        var active = 0
        var stashed = 0
        var noTab = 0
        for id in ids {
            try Task.checkCancellation()
            guard clock.now < deadline else {
                throw MCPError.internalError("cleanup_subagents census did not complete before the deadline.")
            }
            let registered = await Self.cleanupRunIsActive(sessionID: id)
            try Task.checkCancellation()
            if registered || !OracleBackgroundInvocationRegistry.shared.isIdleForDeletion(id) {
                active += 1
                continue
            }
            do {
                let writer = try Self.cleanupWriter(id, workspaceID: workspaceID)
                if Self.writerBlocksCleanup(writer) {
                    active += 1
                    continue
                }
                let carrier = try Self.cleanupCarrier(id, in: census, workspaceID: workspaceID)
                if Self.cleanupTabHasActiveWork(carrier, windows: visibleWindows) {
                    active += 1
                    continue
                }
                carriers[id] = carrier
                writers[id] = writer?.identity
                if action == "archive", carrier == nil { noTab += 1 }
                else if action == "archive", carrier?.stashID != nil { stashed += 1 }
                else { actionable.append(id) }
            } catch {
                refused.insert(id)
                actionable.append(id)
            }
        }
        let frozenCarriers = carriers
        let frozenWriters = writers
        let callerBindingIsCurrent: @MainActor @Sendable () -> Bool = {
            !window.isClosing && window.workspaceManager.activeWorkspaceID == workspaceID
                && window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: sourceTabID) == endpoint
        }
        let authority: @MainActor @Sendable () async -> Bool = {
            guard !Task.isCancelled, clock.now < deadline,
                  callerBindingIsCurrent(),
                  await resolveSpawnSourceTabID(metadata) == sourceTabID,
                  case let .agentSession(current) = await operationCaller(metadata: metadata, targetWindow: window), current == ownerID
            else { return false }
            return callerBindingIsCurrent() && clock.now < deadline
        }
        let liveProof: @MainActor @Sendable (Set<UUID>) -> Bool = { targets in
            let windows = WindowStatesManager.shared.allWindows.filter { !$0.isClosing }
            let current = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: targets)
            for id in targets {
                do {
                    let writer = try Self.cleanupWriter(id, workspaceID: workspaceID)
                    guard writer?.identity == frozenWriters[id], !Self.writerBlocksCleanup(writer),
                          try Self.cleanupCarrier(id, in: current, workspaceID: workspaceID) == frozenCarriers[id]
                    else { return false }
                } catch { return false }
            }
            return true
        }
        let proposed = Array(actionable.prefix(limit))
        let eligible = Array(proposed.prefix { !refused.contains($0) })
        var failed = Set<UUID>()
        var deleted = 0
        var archived = 0
        var attempted = 0
        var stoppedEarly = clock.now >= deadline || Task.isCancelled
        if !stoppedEarly, action == "delete" {
            // Keep the admitted physical owners even if unlink's commit observer closes one.
            let runtimeOwners = WindowStatesManager.shared.sessionRuntimeWindows
            let physicalOwners = Set(visibleWindows.map(ObjectIdentifier.init))
            let workspaceFileURL = workspace.isEphemeral ? nil : window.workspaceManager.workspaceFileURL(for: workspace)
            let result = try await data.deleteOwnedSubagents(
                eligible, ownerID: ownerID, workspace: workspace, deadline: deadline,
                commitIsCurrent: { id in
                    if Self.cleanupLocallyActive(id, workspaceID: workspaceID, carrier: frozenCarriers[id], windows: visibleWindows) {
                        throw AgentSessionDataService.OwnedSubagentBecameActive()
                    }
                    return callerBindingIsCurrent() && liveProof([id])
                },
                canUnlink: { id in
                    if await Self.cleanupRunIsActive(sessionID: id) { throw AgentSessionDataService.OwnedSubagentBecameActive() }
                    return await authority()
                }
            )
            let committed = Set(result.deleted)
            deleted = committed.count
            active += result.skippedActive
            attempted = deleted + result.skippedActive
            if let id = result.failedSessionID { failed.insert(id)
                attempted += 1
            }
            stoppedEarly = result.stoppedEarly
            if result.indexWriteFailed { failed.formUnion(committed) }
            if !committed.isEmpty {
                let expectedTabIDs = frozenCarriers.mapValues(\.tabID)
                let connectionID = metadata.connectionID
                let deletedIDs = result.deleted
                // An unlink is irreversible. Finish its settlement independently of request
                // cancellation and recover the exact carrier in the canonical journal if needed.
                let unsettled = await Task { @MainActor in
                    var referenceFailures = committed
                    var runtimeFailures = Set<UUID>()
                    let requiredByWindow = Dictionary(grouping: committed) {
                        frozenCarriers[$0]?.windowID ?? window.windowID
                    }.mapValues(Set.init)
                    var seen = Set<ObjectIdentifier>()
                    for owner in runtimeOwners where seen.insert(ObjectIdentifier(owner.agentModeViewModel)).inserted {
                        let required = requiredByWindow[owner.windowID] ?? []
                        let verifyWorkspace = physicalOwners.contains(ObjectIdentifier(owner)) && !owner.isClosing
                        let unsettled = await owner.agentModeViewModel.finalizeOwnedSubagentDeletions(
                            committed, workspaceID: workspaceID, workspaceReferenceIDs: verifyWorkspace ? required : [],
                            expectedTabIDs: expectedTabIDs
                        )
                        runtimeFailures.formUnion(unsettled.runtime)
                        if verifyWorkspace, !owner.isClosing, WindowStatesManager.shared.allWindows.contains(where: { $0 === owner }) {
                            referenceFailures.subtract(required.subtracting(unsettled.references))
                        }
                    }
                    if let workspaceFileURL, !referenceFailures.isEmpty {
                        referenceFailures = await window.workspaceManager.settleDeletedAgentSessionReferencesInCanonicalWorkspace(
                            referenceFailures, expectedTabIDs: expectedTabIDs, workspaceID: workspaceID,
                            fileURL: workspaceFileURL, connectionID: connectionID
                        )
                    }
                    // Registration is process-owned; the view models own local bindings.
                    for id in deletedIDs {
                        if let registration = await AgentRunSessionStore.currentRegistration(for: id) {
                            await AgentRunSessionStore.cleanup(registration: registration)
                        }
                    }
                    return runtimeFailures.union(referenceFailures)
                }.value
                failed.formUnion(unsettled)
            }
        } else if !stoppedEarly {
            var verified: [UUID] = []
            var deferredHeaderFailure: UUID?
            for id in eligible {
                guard clock.now < deadline, !Task.isCancelled else { stoppedEarly = true
                    break
                }
                do {
                    #if DEBUG
                        try await Self.beforeArchiveHeaderReadForTesting?(id)
                    #endif
                    let header = try await data.ownedSubagentHeader(sessionID: id, ownerID: ownerID, workspace: workspace)
                    try Task.checkCancellation()
                    guard clock.now < deadline, header != nil else { throw AgentSessionDestructiveCommitRefused() }
                    verified.append(id)
                } catch {
                    if error is CancellationError || clock.now >= deadline || Task.isCancelled {
                        stoppedEarly = true
                    } else {
                        // Charge a read refusal only if the verified prefix settles first.
                        deferredHeaderFailure = id
                    }
                    break
                }
            }
            let organizer = OpenWindowsAgentSessionOrganizer()
            // The first UUID in each group determines order; one stash/save per carrier.
            let groups = Dictionary(grouping: verified, by: { frozenCarriers[$0]?.windowID })
            var admittedWindows = Set<Int>()
            archiveWindows: for first in verified where !stoppedEarly {
                guard let windowID = frozenCarriers[first]?.windowID, admittedWindows.insert(windowID).inserted else { continue }
                guard await authority() else {
                    stoppedEarly = clock.now >= deadline || Task.isCancelled
                    if !stoppedEarly { failed.insert(first)
                        attempted += 1
                    }
                    break
                }
                guard let carrier = frozenCarriers[first], let carrierWindow = visibleWindows.first(where: { $0.windowID == carrier.windowID }) else {
                    failed.insert(first)
                    attempted += 1
                    break
                }
                var pending = Set(groups[windowID] ?? [])
                while !pending.isEmpty {
                    let group = pending
                    var becameActive = Set<UUID>()
                    let outcome = await organizer.archiveOwnedSubagents(
                        group, in: carrierWindow, workspaceID: workspaceID,
                        validateBeforeRequiredSave: {
                            for id in group {
                                guard clock.now < deadline, !Task.isCancelled else { return false }
                                if await Self.cleanupRunIsActive(sessionID: id) {
                                    becameActive.insert(id)
                                    return false
                                }
                                guard await (try? data.ownedSubagentHeader(sessionID: id, ownerID: ownerID, workspace: workspace)) != nil
                                else { return false }
                            }
                            return await authority()
                        },
                        isAuthorized: {
                            guard clock.now < deadline, !Task.isCancelled, callerBindingIsCurrent() else { return false }
                            becameActive.formUnion(group.filter {
                                Self.cleanupLocallyActive($0, workspaceID: workspaceID, carrier: frozenCarriers[$0], windows: visibleWindows)
                            })
                            return becameActive.isEmpty
                                && group.allSatisfy { !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: $0) }
                                && liveProof(group)
                        }
                    )
                    if outcome.archived.isEmpty, outcome.failures.isEmpty {
                        if clock.now >= deadline || Task.isCancelled {
                            stoppedEarly = true
                            break archiveWindows
                        }
                        // No stash committed. Remove the busy rows and retry only their idle peers.
                        if !becameActive.isEmpty {
                            active += becameActive.count
                            attempted += becameActive.count
                            pending.subtract(becameActive)
                            continue
                        }
                    }
                    archived += outcome.archived.count
                    attempted += group.count
                    let unresolved = group.subtracting(outcome.archived)
                    failed.formUnion(unresolved)
                    if !unresolved.isEmpty { break archiveWindows }
                    break
                }
            }
            if let id = deferredHeaderFailure, failed.isEmpty, attempted == verified.count {
                if clock.now >= deadline || Task.isCancelled {
                    stoppedEarly = true
                } else if !stoppedEarly {
                    failed.insert(id)
                    attempted += 1
                }
            }
        }
        if !stoppedEarly, failed.isEmpty, attempted == eligible.count, let id = proposed.dropFirst(eligible.count).first {
            if clock.now >= deadline || Task.isCancelled {
                stoppedEarly = true
            } else {
                failed.insert(id)
                attempted += 1
            }
        }
        var receipt: [String: Value] = [
            "deleted_count": .int(deleted), "archived_count": .int(archived), "skipped_active_count": .int(active),
            "already_archived_count": .int(stashed), "no_tab_count": .int(noTab), "failed_count": .int(failed.count),
            "remaining_count": .int(actionable.count - attempted)
        ]
        if stoppedEarly { receipt["stopped_early"] = .bool(true) }
        return .object(receipt)
    }

    private func executeListAgents(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        let availability = targetWindow.apiSettingsViewModel.agentModeAvailabilityContext
        let workspaceID = targetWindow.workspaceManager.activeWorkspace?.id
        let openCodeWorkspacePath = targetWindow.workspaceManager.activeWorkspace?.repoPaths.first
        let rolesOnly = try parseBool(args["roles_only"], name: "roles_only", defaultValue: false)
        return try await Self.listAgents(
            availability: availability, workspaceID: workspaceID, openCodeWorkspacePath: openCodeWorkspacePath,
            rolesOnly: rolesOnly, restrictedDiscovery: restrictDiscoveryToRoleLabels(workspaceID),
            openCodeOneShotObservationProvider: openCodeOneShotObservationProvider
        )
    }

    static func listAgents(
        availability: AgentModelCatalog.AvailabilityContext, workspaceID: UUID?, openCodeWorkspacePath: String?,
        rolesOnly: Bool, restrictedDiscovery: Bool,
        openCodeOneShotObservationProvider: @escaping AgentMCPModelParameterSupport.OneShotObservationProvider = AgentMCPModelParameterSupport.liveOneShotObservationProvider
    ) async throws -> Value {
        let omitAgentCatalog = rolesOnly || restrictedDiscovery
        // Demand-scoped OpenCode enrichment is expensive: each uncached entry can drive a
        // serialized disposable-controller probe. Restrict OpenCode enrichment to the
        // advertised current/default model and dedupe canonical models so one enumeration
        // performs at most one probe. Cursor is synchronous and cheap.
        var probedOpenCodeCanonicals = Set<String>()
        let openCodeCurrentModelRaw: String? = await OpenCodeACPModelPollingService.shared
            .latestSnapshot()?.models.currentModelRaw
        let openCodeEnrichmentTargetRaw = openCodeCurrentModelRaw
            ?? AgentModelCatalog.discoveryAgents(availability: availability)
            .first(where: { $0.agent.acpProviderID == .openCode })?.defaults.modelRaw
        /// Returns whether an OpenCode enumeration for `agent`/`modelRaw` should acquire
        /// metadata now: deduped per canonical model, and targeted at the advertised
        /// current/default model only so list_agents never starts N serialized controllers.
        func shouldEnrichOpenCodeModel(agent: AgentProviderKind, modelRaw: String) -> Bool {
            guard agent.acpProviderID == .openCode else { return true }
            let canonical = ACPModelParameterIdentity.canonicalBaseModelRaw(modelRaw, providerID: .openCode)
            guard !probedOpenCodeCanonicals.contains(canonical) else { return false }
            guard let openCodeEnrichmentTargetRaw,
                  ACPModelParameterIdentity.canonicalBaseModelRaw(openCodeEnrichmentTargetRaw, providerID: .openCode) == canonical
            else { return false }
            probedOpenCodeCanonicals.insert(canonical)
            return true
        }
        var agents: [Value] = []
        for entry in omitAgentCatalog ? [] : AgentModelCatalog.discoveryAgents(availability: availability) {
            // Flatten all models — each start target becomes its own entry.
            //
            // Role-label mappings (explore/engineer/pair/design) are the sole
            // responsibility of the top-level `task_labels` array. Per-agent
            // model entries intentionally omit suitability/role-like tags to
            // prevent clients from inferring role mappings from explicit
            // compound model_id targets.
            var modelObjects: [Value] = []
            for model in entry.models {
                if model.hasMultipleTargets {
                    for target in model.startTargets {
                        var obj: [String: Value] = [
                            "model_id": .string(target.selectionID.rawValue),
                            "name": .string(target.name)
                        ]
                        if let effort = target.reasoningEffort {
                            obj["reasoning_effort"] = .string(effort.rawValue)
                        }
                        if entry.agent.acpProviderID != nil,
                           shouldEnrichOpenCodeModel(agent: entry.agent, modelRaw: target.modelRaw)
                        {
                            // Discovery failure is already reduced to empty inside
                            // `definitions`; a throwing `try await` here preserves the
                            // cancellation the support layer now correctly rethrows.
                            let parameters = try await AgentMCPModelParameterSupport.definitionValues(
                                agent: entry.agent,
                                modelRaw: target.modelRaw,
                                workspacePath: openCodeWorkspacePath,
                                oneShot: openCodeOneShotObservationProvider
                            )
                            if !parameters.isEmpty {
                                obj["model_parameters"] = .array(parameters)
                            }
                        }
                        modelObjects.append(.object(obj))
                    }
                } else {
                    var obj: [String: Value] = [
                        "name": .string(model.name)
                    ]
                    if let modelID = model.modelID {
                        obj["model_id"] = .string(modelID)
                    }
                    if entry.agent.acpProviderID != nil,
                       shouldEnrichOpenCodeModel(agent: entry.agent, modelRaw: model.id)
                    {
                        let parameters = try await AgentMCPModelParameterSupport.definitionValues(
                            agent: entry.agent,
                            modelRaw: model.id,
                            workspacePath: openCodeWorkspacePath,
                            oneShot: openCodeOneShotObservationProvider
                        )
                        if !parameters.isEmpty {
                            obj["model_parameters"] = .array(parameters)
                        }
                    }
                    modelObjects.append(.object(obj))
                }
            }

            var agentObj: [String: Value] = [
                "name": .string(entry.agent.displayName),
                "available": .bool(entry.available),
                "capabilities": .array(entry.capabilities.map(Value.string)),
                "models": .array(modelObjects)
            ]
            if let selID = entry.defaults.selectionID {
                agentObj["default_model_id"] = .string(selID.rawValue)
            }
            agents.append(.object(agentObj))
        }
        // Build task labels with effective workspace/global role defaults. These remain
        // visible even when restricted discovery hides the extra per-agent
        // catalog, because callers need to understand which concrete model each
        // role label resolves to.
        let taskLabelEntries = MCPAgentRoleDefaultsService.resolutions(availability: availability, workspaceID: workspaceID).map { res -> Value in
            let recommendedID = AgentModelSelectionID(
                agentRaw: res.recommended.agent.rawValue,
                modelRaw: res.recommended.modelRaw
            )
            let object: [String: Value] = [
                "label": .string(res.roleLabel),
                "description": .string(res.roleDescription),
                "model_id": .string(res.selectionID.rawValue),
                "name": .string(res.effectiveDisplayName),
                "recommended_model_id": .string(recommendedID.rawValue),
                "recommended_name": .string(res.recommendedDisplayName),
                "has_custom_override": .bool(res.hasCustomOverride),
                "override_unavailable": .bool(res.overrideUnavailable)
            ]
            return .object(object)
        }

        var result: [String: Value] = [
            "task_labels": .array(taskLabelEntries)
        ]
        if !omitAgentCatalog {
            result["agents"] = .array(agents)
        }
        return .object(result)
    }

    private func executeListSessions(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.list_sessions.")
        }
        let agentModeVM = targetWindow.agentModeViewModel
        let caller = await operationCaller(metadata: metadata, targetWindow: targetWindow)
        let discoveryScope = DomainAgentSessionOperationAuthorizer.discoveryScope(for: caller)
        if discoveryScope == .none {
            return .object([
                "sessions": .array([]),
                "scope": .string("unresolved_caller"),
                "note": .string("Caller routing is unresolved; no sessions can be listed. This does not mean the workspace is empty.")
            ])
        }
        let indexStore = agentModeVM.sessionIndexStore
        let owner = indexStore.sessionIndexOwner
        let latestOwner = indexStore.latestSessionIndexOwner
        func checkOwner() throws {
            guard !targetWindow.isClosing, try requireTargetWindow() === targetWindow,
                  targetWindow.workspaceManager.activeWorkspace?.id == workspace.id,
                  indexStore.sessionIndexOwner == owner, indexStore.latestSessionIndexOwner == latestOwner
            else {
                throw MCPError.invalidParams("Session discovery context changed while reading; retry the request.")
            }
        }
        try checkOwner()
        let agentFilter = normalizedString(args["agent"])?.lowercased()
        let stateFilter = normalizedString(args["state"])
        let limit = max(1, args["limit"]?.intValue ?? 100)

        let persisted = try await AgentSessionDataService.shared.listAgentSessionsMeta(for: workspace)
        #if DEBUG
            await testAfterListMetadata?()
        #endif
        try Task.checkCancellation()
        let currentCaller = await operationCaller(metadata: metadata, targetWindow: targetWindow)
        try checkOwner()
        guard currentCaller == caller else {
            throw MCPError.invalidParams("Session discovery caller changed while reading; retry the request.")
        }
        // Everything below is synchronous: captured metadata cannot be mixed with another
        // activation's live/index rows or disclosed after the requesting caller changed.
        var entriesByID: [UUID: [String: Value]] = [:]
        for meta in persisted {
            entriesByID[meta.id] = AgentManageSessionSummary.object(
                sessionID: meta.id,
                name: meta.name,
                lastModified: meta.lastModified,
                itemCount: meta.itemCount,
                agentRaw: meta.agentKind,
                modelRaw: meta.agentModel,
                stateRaw: meta.lastRunState,
                isLive: false,
                parentSessionID: meta.parentSessionID,
                isMCPOriginated: meta.isMCPOriginated,
                modelParameterSelections: meta.acpModelParameterSelections
            )
        }

        for entry in agentModeVM.sessionIndex.values {
            entriesByID[entry.id] = AgentManageSessionSummary.object(
                sessionID: entry.id,
                name: entry.name,
                lastModified: entry.savedAt,
                itemCount: entry.itemCount,
                agentRaw: entry.agentKindRaw,
                modelRaw: entry.agentModelRaw,
                stateRaw: entry.lastRunStateRaw,
                isLive: agentModeVM.sessions[entry.tabID] != nil,
                parentSessionID: entry.parentSessionID ?? entriesByID[entry.id]?["parent_session_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                isMCPOriginated: entry.isMCPOriginated,
                modelParameterSelections: entry.acpModelParameterSelections
            )
        }

        for session in agentModeVM.sessions.values {
            guard let activeSessionID = session.activeAgentSessionID else { continue }
            let tabName = targetWindow.workspaceManager.composeTab(with: session.tabID)?.name
            entriesByID[activeSessionID] = AgentManageSessionSummary.object(
                sessionID: activeSessionID,
                name: tabName ?? "Agent Session",
                lastModified: session.lastActivityAt,
                itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
                agentRaw: session.selectedAgent.rawValue,
                modelRaw: session.selectedModelRaw,
                stateRaw: session.runState.rawValue,
                isLive: true,
                // A loading carrier has no provenance yet. Do not erase the persisted immutable
                // spawn parent with its default nil. A completed load remains authoritative, even nil.
                parentSessionID: session.hasLoadedPersistedState ? session.parentSessionID
                    : entriesByID[activeSessionID]?["parent_session_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                isMCPOriginated: session.isMCPOriginated,
                modelParameterSelections: session.acpModelParameterSelections
            )
        }

        // Agent-origin discovery is filtered to the caller's direct children so an unrelated sibling
        // cannot be enumerated before a target operation is attempted. An Agent Mode run whose
        // routing did not resolve exactly sees nothing rather than everything.
        let scoped: [[String: Value]] = switch discoveryScope {
        case .unrestricted:
            Array(entriesByID.values)
        case let .directChildren(parentID):
            entriesByID.values.filter { object in
                object["parent_session_id"]?.stringValue == parentID.uuidString
            }
        case .none:
            []
        }

        let filtered = scoped.filter { object in
            let agentObject = object["agent"]?.objectValue
            let agent = (
                agentObject?["id"]?.stringValue
                    ?? agentObject?["name"]?.stringValue
                    ?? object["agent"]?.stringValue
                    ?? ""
            ).lowercased()
            if let agentFilter, agent != agentFilter { return false }
            if let stateFilter, !AgentManageSessionSummary.matchesState(object: object, filter: stateFilter) { return false }
            return true
        }
        .sorted {
            let lhs = $0["last_modified"]?.stringValue ?? ""
            let rhs = $1["last_modified"]?.stringValue ?? ""
            return lhs > rhs
        }

        var result: [String: Value] = [
            "sessions": .array(Array(filtered.prefix(limit)).map(Value.object))
        ]
        switch discoveryScope {
        case .unrestricted:
            break // Preserve the external administrative result shape.
        case .directChildren:
            result["scope"] = .string("spawned_by_caller")
            result["workspace_id"] = .string(workspace.id.uuidString)
            result["returned_count"] = .int(min(filtered.count, limit))
            result["matching_child_count"] = .int(filtered.count)
            result["truncated"] = .bool(filtered.count > limit)
            result["note"] = .string(
                "These are matching direct child sessions only, not a workspace inventory; zero children does not mean this workspace is empty. "
                    + OverseerAuthorizationEngine.current.childListingGuidance(workspaceID: workspace.id)
                    + "Tool discovery grants no authority."
            )
        case .none:
            result["scope"] = .string("unresolved_caller")
            result["note"] = .string("Caller routing is unresolved; no sessions can be listed. This does not mean the workspace is empty.")
        }
        return .object(result)
    }

    /// Sidebar pin state is workspace-wide UI state, not a child-session control capability.
    /// A model-run connection cannot mutate or enumerate another user's pinned rows.
    private func requireAdministrativePinCaller(targetWindow: WindowState) async throws {
        let metadata = await captureRequestMetadata()
        guard await operationCaller(metadata: metadata, targetWindow: targetWindow) == .administrativePrincipal else {
            throw MCPError.invalidParams("Session pin management requires an external administrative MCP connection.")
        }
    }

    private func pinnedSessionRows(
        targetWindow: WindowState,
        workspace: WorkspaceModel
    ) -> [AgentModeViewModel.SidebarSession] {
        targetWindow.agentModeViewModel.sidebarSessions(for: workspace.composeTabs)
            .filter { $0.isPinned && $0.sessionID != nil }
    }

    private func executeListPinnedSessions() async throws -> Value {
        let targetWindow = try requireTargetWindow()
        try await requireAdministrativePinCaller(targetWindow: targetWindow)
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.list_pinned_sessions.")
        }
        let tabsByID = Dictionary(uniqueKeysWithValues: workspace.composeTabs.map { ($0.id, $0) })
        let rows = pinnedSessionRows(targetWindow: targetWindow, workspace: workspace)
        return .object([
            "workspace_id": .string(workspace.id.uuidString),
            "session_ids": .array(rows.compactMap { $0.sessionID.map { .string($0.uuidString) } }),
            "sessions": .array(rows.compactMap { row in
                guard let sessionID = row.sessionID else { return nil }
                return .object([
                    "session_id": .string(sessionID.uuidString),
                    "tab_id": .string(row.tabID.uuidString),
                    "name": .string(row.title),
                    "pinned_order": tabsByID[row.tabID]?.pinnedOrder.map(Value.int) ?? .null
                ])
            })
        ])
    }

    private func executeSetSessionPin(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        try await requireAdministrativePinCaller(targetWindow: targetWindow)
        let reference = try requireNonEmptyString(args["session_id"], name: "session_id")
        guard let sessionID = UUID(uuidString: reference),
              let workspace = targetWindow.workspaceManager.activeWorkspace,
              let row = targetWindow.agentModeViewModel.sidebarSessions(for: workspace.composeTabs)
              .first(where: { $0.sessionID == sessionID })
        else {
            throw AgentSessionTargetOperationGuard.denialError(reference: reference)
        }
        guard let requested = args["pinned"] else {
            throw MCPError.invalidParams("pinned is required.")
        }
        let pinned = try parseBool(requested, name: "pinned", defaultValue: false)
        let report = targetWindow.promptManager.setComposeTabsPinned(
            pinned,
            for: [row.tabID],
            isMutationContextCurrent: { targetWindow.workspaceManager.activeWorkspaceID == workspace.id }
        )
        guard !report.contextRejected else {
            throw MCPError.invalidParams("The active workspace or session changed before pinning.")
        }
        return .object([
            "session_id": .string(sessionID.uuidString),
            "pinned": .bool(pinned),
            "changed": .bool(!report.updatedTabIDs.isEmpty)
        ])
    }

    /// Full-list compare-and-swap prevents a second MCP writer from silently displacing pins.
    /// All validation and the workspace mutation run on the MainActor without suspension.
    private func executeReorderPinnedSessions(args: [String: Value]) async throws -> Value {
        let targetWindow = try requireTargetWindow()
        try await requireAdministrativePinCaller(targetWindow: targetWindow)
        let expectedIDs = try parseSessionIDs(args["expected_session_ids"], name: "expected_session_ids")
        let desiredIDs = try parseSessionIDs(args["session_ids"], name: "session_ids")
        guard Set(expectedIDs) == Set(desiredIDs) else {
            throw MCPError.invalidParams("session_ids must contain exactly the expected pinned sessions.")
        }
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.reorder_pinned_sessions.")
        }
        let rows = pinnedSessionRows(targetWindow: targetWindow, workspace: workspace)
        let currentIDs = rows.compactMap(\.sessionID)
        guard currentIDs == expectedIDs else {
            throw MCPError.invalidParams("Pinned session order changed; call list_pinned_sessions and retry with its current order.")
        }
        let tabIDBySessionID = Dictionary(rows.compactMap { row in
            row.sessionID.map { ($0, row.tabID) }
        }, uniquingKeysWith: { first, _ in first })
        guard tabIDBySessionID.count == rows.count else {
            throw MCPError.invalidParams("Pinned sessions contain duplicate identities.")
        }
        let orderedTabIDs = desiredIDs.compactMap { tabIDBySessionID[$0] }
        guard orderedTabIDs.count == desiredIDs.count else {
            throw MCPError.invalidParams("The pinned session set changed before reordering.")
        }
        let rankByTabID = Dictionary(uniqueKeysWithValues: orderedTabIDs.enumerated().map { ($0.element, $0.offset) })
        let previewTabs = workspace.composeTabs.map { tab -> ComposeTabState in
            var preview = tab
            if let rank = rankByTabID[tab.id] {
                preview.pinnedOrder = rank
            }
            return preview
        }
        let projectedIDs = targetWindow.agentModeViewModel.sidebarSessions(for: previewTabs)
            .filter(\.isPinned)
            .compactMap(\.sessionID)
        guard projectedIDs == desiredIDs else {
            throw MCPError.invalidParams("Thread grouping prevents the requested pinned order from being displayed.")
        }
        guard targetWindow.promptManager.setPinnedComposeTabOrder(orderedTabIDs, workspaceID: workspace.id) else {
            throw MCPError.invalidParams("The active workspace or pinned sessions changed before reordering.")
        }
        return .object([
            "workspace_id": .string(workspace.id.uuidString),
            "session_ids": .array(desiredIDs.map { .string($0.uuidString) })
        ])
    }

    private func parseSessionIDs(_ value: Value?, name: String) throws -> [UUID] {
        guard let values = value?.arrayValue else {
            throw MCPError.invalidParams("\(name) must be an array of session UUIDs.")
        }
        var ids: [UUID] = []
        var seen = Set<UUID>()
        for item in values {
            guard let raw = item.stringValue,
                  let id = UUID(uuidString: raw),
                  seen.insert(id).inserted
            else {
                throw MCPError.invalidParams("\(name) must contain unique session UUIDs.")
            }
            ids.append(id)
        }
        return ids
    }

    private func executeGetLog(args: [String: Value]) async throws -> Value {
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.get_log.")
        }
        let offset = max(0, args["offset"]?.intValue ?? 0)
        let limit = max(1, args["limit"]?.intValue ?? 20)

        let agentModeVM = targetWindow.agentModeViewModel
        // Authorize *before* touching the target. `resolveTranscript` hydrates a live session or
        // loads its full persisted transcript, so running it first performs target-side work — and
        // surfaces target-specific errors — on behalf of a caller that may be about to be denied.
        try await authorizeSessionReference(
            operation: .manageGetLog,
            reference: sessionReference,
            metadata: metadata,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
        let transcriptInfo = try await resolveTranscript(
            reference: sessionReference,
            workspace: workspace,
            agentModeVM: agentModeVM
        )
        let totalTurns = transcriptInfo.transcript.turns.count
        let slicedTurns = Array(transcriptInfo.transcript.turns.dropFirst(offset).prefix(limit))
        let slicedTranscript = AgentTranscript(
            version: transcriptInfo.transcript.version,
            turns: slicedTurns,
            nextSequenceIndex: transcriptInfo.transcript.nextSequenceIndex,
            compactionFrontier: nil
        )

        var result: [String: Value] = [
            "session_id": .string(transcriptInfo.sessionID.uuidString),
            "turn_offset": .int(offset),
            "turn_limit": .int(limit),
            "returned_turn_count": .int(slicedTurns.count),
            "total_turns": .int(totalTurns),
            "transcript_xml": .string(
                AgentTranscriptIO.buildSpartanLogXML(from: slicedTranscript)
            )
        ]
        if let name = transcriptInfo.name, !name.isEmpty {
            result["name"] = .string(name)
        }
        return .object(result)
    }

    private func executeExtractHandoff(args: [String: Value]) async throws -> Value {
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.extract_handoff.")
        }

        let includeFileContents = try parseBool(
            args["include_file_contents"],
            name: "include_file_contents",
            defaultValue: false
        )
        let outputPath = try AgentHandoffOutputFile.pathArgument(args["output_path"])
        let inline = try parseBool(
            args["inline"],
            name: "inline",
            defaultValue: outputPath == nil
        )
        let overwrite = try parseBool(
            args["overwrite"],
            name: "overwrite",
            defaultValue: true
        )
        let maxTranscriptItems = try Self.clampedInt(
            args["max_transcript_items"],
            name: "max_transcript_items",
            defaultValue: 200,
            minValue: 1,
            maxValue: 1000
        )
        let maxToolArgsCharacters = try Self.clampedInt(
            args["max_tool_args_characters"],
            name: "max_tool_args_characters",
            defaultValue: 2000,
            minValue: 0,
            maxValue: 20000
        )
        let upToItemID: UUID?
        if let rawCutoff = normalizedString(args["up_to_item_id"]) {
            guard let parsed = UUID(uuidString: rawCutoff) else {
                throw MCPError.invalidParams("up_to_item_id must be a valid UUID.")
            }
            upToItemID = parsed
        } else {
            upToItemID = nil
        }

        let agentModeVM = targetWindow.agentModeViewModel
        // Authorize *before* touching the target, for the same reason as `get_log`:
        // `resolveHandoffSession` hydrates a live session or loads its full persisted transcript.
        try await authorizeSessionReference(
            operation: .manageExtractHandoff,
            reference: sessionReference,
            metadata: metadata,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
        let sessionInfo = try await resolveHandoffSession(
            reference: sessionReference,
            workspace: workspace,
            targetWindow: targetWindow,
            agentModeVM: agentModeVM
        )
        if let upToItemID {
            guard AgentTranscriptIO.isValidHandoffExportCutoffRowID(upToItemID, in: sessionInfo.transcript) else {
                throw MCPError.invalidParams("up_to_item_id was not found in the session transcript.")
            }
        }

        var fileContentsBlock: String?
        var includedFileContents = false
        var fileContentsStatus = "not_requested"
        if includeFileContents {
            guard sessionInfo.isLive, let sourceTabID = sessionInfo.sourceTabID else {
                throw MCPError.invalidParams("include_file_contents is only available for a live Agent Mode session; persisted sessions can export transcript-only handoff payloads.")
            }
            guard agentModeVM.currentTabID == sourceTabID else {
                throw MCPError.invalidParams("include_file_contents requires the live source session's tab to be the active tab so the current file selection can be snapshotted reliably.")
            }
            let block = await agentModeVM.buildCurrentTabHandoffFileContentsBlock(tokenCap: 60000)
            if block.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fileContentsStatus = "empty_selection"
            } else {
                fileContentsBlock = block
                includedFileContents = true
                fileContentsStatus = "included"
            }
        }

        let transcriptXML = AgentTranscriptIO.buildForkTranscriptXML(
            from: sessionInfo.transcript,
            upToRowID: upToItemID,
            maxTranscriptItems: maxTranscriptItems,
            maxToolArgsCharacters: maxToolArgsCharacters
        )
        let deliveryID = UUID().uuidString
        let handoffXML = AgentModeViewModel.composeSessionHandoffPayload(
            sourceTabName: sessionInfo.sourceTabName,
            sourceAgentName: sessionInfo.sourceAgentName,
            sourceModelName: sessionInfo.sourceModelName,
            fileContentsBlock: fileContentsBlock,
            transcriptXML: transcriptXML,
            deliveryID: deliveryID
        )
        let payloadBytes = Data(handoffXML.utf8).count

        var result: [String: Value] = [
            "session_id": .string(sessionInfo.sessionID.uuidString),
            "name": .string(sessionInfo.name),
            "content_kind": .string("forked_session"),
            "source": .string(sessionInfo.isLive ? "live" : "persisted"),
            "source_tab_name": .string(sessionInfo.sourceTabName),
            "delivery_id": .string(deliveryID),
            "included_file_contents": .bool(includedFileContents),
            "file_contents_status": .string(fileContentsStatus),
            "inline": .bool(inline),
            "bytes": .int(payloadBytes),
            "max_transcript_items": .int(maxTranscriptItems),
            "max_tool_args_characters": .int(maxToolArgsCharacters)
        ]
        if let upToItemID {
            result["up_to_item_id"] = .string(upToItemID.uuidString)
        }
        if inline {
            result["handoff_xml"] = .string(handoffXML)
        }
        if let outputPath {
            let writeResult = try await AgentHandoffOutputFile.write(
                handoffXML,
                to: outputPath,
                overwrite: overwrite,
                homeDirectory: FileManager.default.homeDirectoryForCurrentUser
            )
            result["output_path"] = .string(writeResult.path)
            result["bytes_written"] = .int(writeResult.bytes)
        }
        return .object(result)
    }

    private func executeCreateSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.create_session.")
        }
        let agentModeVM = targetWindow.agentModeViewModel
        let sourceTabID = await resolveSpawnSourceTabID(metadata)
        try agentModeVM.mcpValidateAgentRunSpawnAllowed(sourceTabID: sourceTabID)
        let spawnParentSessionID = await resolveSpawnParentSessionID(metadata, targetWindow)
        if sourceTabID != nil, spawnParentSessionID == nil {
            throw MCPError.invalidParams(
                "agent_manage.create_session was routed from an Agent Mode run, but its source Agent session is unavailable. Reconnect the agent MCP client or retry after the source session finishes loading."
            )
        }
        // create_session always creates a new session — default to the effective engineer role when model_id is omitted.
        // Validate selection before creating a target to avoid phantom sessions on bad model_id.
        let selection = try AgentMCPSelectionResolver.resolve(
            modelID: normalizedString(args["model_id"]),
            defaultTaskLabel: .engineer,
            availability: targetWindow.apiSettingsViewModel.agentModeAvailabilityContext,
            workspaceID: workspace.id
        )
        let resolved = resolvedModelAndEffort(agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, args: args)
        // Scope-only: guardrails of every scope the creator belongs to, and auto-join stamping.
        let spawnAdmission = try DelegationSpawnAdmission.admitOrThrow(creatorSessionID: spawnParentSessionID)
        defer { DelegationSpawnAdmission.finish(spawnAdmission) }
        let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
            tabID: nil,
            sessionID: nil,
            createIfNeeded: true,
            sessionName: normalizedString(args["session_name"]),
            parentSessionID: spawnParentSessionID,
            inheritWorktreeBindings: false,
            expectedWorkspaceID: workspace.id
        )
        if target.origin == .createdNewTab, let createdSessionID = target.sessionID {
            await DelegationSpawnAdmission.stamp(
                spawnAdmission, newSessionID: createdSessionID, viewModel: agentModeVM,
                creationHandle: target.creationHandle
            )
        }
        // The new member is visible to the projector now; the reservation is not held any longer.
        DelegationSpawnAdmission.finish(spawnAdmission)
        do {
            #if DEBUG
                await testAfterTargetResolution?(target)
            #endif
            // Validate explicit model parameters inside the discard-on-failure scope. A throw
            // during parsing/acquisition/validation/cancellation must not leak the allocated
            // target; for the Cursor path the parameters are parsed after target allocation and
            // rejected before configuration is applied. The effective workspace is resolved
            // from the same source the composer uses (`effectiveWorkspacePath(for:)`), so a
            // worktree-bound session validates against its real OpenCode config. A genuine
            // resolution failure (worktree unavailable/mismatched) or cancellation propagates
            // rather than silently acquiring from the repo root; only an explicitly absent
            // binding falls back.
            let createParameterWorkspacePath: String?
            do {
                createParameterWorkspacePath = try agentModeVM.session(for: target.tabID, createIfNeeded: false)
                    .flatMap { try agentModeVM.effectiveWorkspacePath(for: $0) }
                    ?? workspace.repoPaths.first
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.invalidParams(
                    "Failed to resolve the session workspace for model parameter validation: \(error.localizedDescription)"
                )
            }
            let explicitModelParameterSelections = try await AgentMCPModelParameterSupport.resolve(
                value: args["model_parameters"],
                agent: resolved.agent.flatMap { AgentProviderKind(rawValue: $0) },
                modelRaw: resolved.model,
                workspacePath: createParameterWorkspacePath,
                oneShot: openCodeOneShotObservationProvider
            )
            // A role-label create inherits the role's stored pin as a baseline, captured with
            // the role resolution above. Explicit request parameters override matching
            // identities; a compound
            // model_id inherits nothing, because the resolver hands back no baseline for one — which
            // is why the merge needs no role check here.
            let modelParameterSelections = AgentMCPModelParameterSupport.merged(
                inherited: selection.modelParameterSelections,
                explicit: explicitModelParameterSelections
            )
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try await agentModeVM.mcpConfigureSession(
                tabID: target.tabID,
                agentRaw: resolved.agent,
                modelRaw: resolved.model,
                reasoningEffortRaw: resolved.effort,
                workspaceAuthority: .init(
                    target: target,
                    expectedWorkspaceID: workspace.id,
                    allowMatchingControlledSession: false
                ),
                creationHandle: target.creationHandle
            )
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try agentModeVM.mcpApplyModelParameterSelections(
                tabID: target.tabID,
                selections: modelParameterSelections,
                creationHandle: target.creationHandle
            )
            try await bindCurrentRequestToTab(target.tabID, metadata)
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            guard let sessionID = target.sessionID else {
                throw MCPError.internalError("Failed to resolve created agent session ID.")
            }
            try await agentModeVM.mcpActivateControlContext(
                forTabID: target.tabID,
                sessionID: sessionID,
                originatingConnectionID: metadata.connectionID,
                taskLabelKind: selection.taskLabelKind,
                startPending: false,
                creationHandle: target.creationHandle
            )
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try Task.checkCancellation()
            guard await agentModeVM.commitConfiguredSessionCreation(target: target) else {
                throw MCPError.internalError("Failed to persist the configured agent session.")
            }
            try Task.checkCancellation()
        } catch {
            agentModeVM.failSessionCreation(
                target.creationHandle,
                message: "This session did not finish its initial configuration. Create a new session."
            )
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw error
        }
        guard let session = agentModeVM.session(for: target.tabID, createIfNeeded: false) else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.internalError("Failed to create agent session state.")
        }
        agentModeVM.mcpAcceptSessionTarget(target)
        let sessionName = targetWindow.workspaceManager.composeTab(with: target.tabID)?.name ?? "Agent Session"
        return .object(AgentManageSessionSummary.object(
            sessionID: session.activeAgentSessionID,
            name: sessionName,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            parentSessionID: session.parentSessionID,
            isMCPOriginated: session.isMCPOriginated,
            modelParameterSelections: session.acpModelParameterSelections
        ))
    }

    private func executeResumeSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.resume_session.")
        }
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let agentModeVM = targetWindow.agentModeViewModel
        let sourceTabID = await resolveSpawnSourceTabID(metadata)
        try agentModeVM.mcpValidateAgentRunSpawnAllowed(sourceTabID: sourceTabID)
        let spawnParentSessionID = await resolveSpawnParentSessionID(metadata, targetWindow)
        if sourceTabID != nil, spawnParentSessionID == nil {
            throw MCPError.invalidParams(
                "agent_manage.resume_session was routed from an Agent Mode run, but its source Agent session is unavailable. Reconnect the agent MCP client or retry after the source session finishes loading."
            )
        }
        guard let sessionID = try await agentModeVM.mcpResolveSessionID(reference: sessionReference, workspace: workspace) else {
            throw MCPError.invalidParams("Session '\(sessionReference)' was not found in the active workspace.")
        }
        try await AgentSessionTargetOperationGuard.require(
            operation: .manageResume,
            caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
            sessionID: sessionID,
            reference: sessionReference,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
        _ = try await agentModeVM.mcpPreflightResidentActivation(sessionID: sessionID)
        let selection = try AgentMCPSelectionResolver.resolve(
            modelID: normalizedString(args["model_id"]),
            availability: targetWindow.apiSettingsViewModel.agentModeAvailabilityContext,
            workspaceID: workspace.id
        )
        let resolved = resolvedModelAndEffort(agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, args: args)
        let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
            tabID: nil,
            sessionID: sessionID,
            createIfNeeded: true,
            sessionName: nil,
            parentSessionID: spawnParentSessionID,
            inheritWorktreeBindings: false,
            expectedWorkspaceID: workspace.id
        )
        let hadMatchingMCPControl = agentModeVM.session(for: target.tabID, createIfNeeded: false)?.mcpControlContext?.sessionID == sessionID
        let expectedConfigurationTarget = agentModeVM.session(for: target.tabID, createIfNeeded: false)?.persistentBindingTransitionToken()
        var ownedActivation: AgentModeViewModel.AgentMCPControlContext?
        do {
            #if DEBUG
                await testAfterTargetResolution?(target)
            #endif
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
            let hydratedSession = await agentModeVM.ensureSessionReady(tabID: target.tabID)
            let hasExplicitConfigurationChange = normalizedString(args["model_id"]) != nil
                || normalizedString(args["reasoning_effort"]) != nil
                || args["model_parameters"] != nil
            if hydratedSession.runState.isActive, hasExplicitConfigurationChange {
                throw MCPError.invalidParams(
                    "Cannot change model settings while this session is actively running. Retry resume_session after the current run completes."
                )
            }
            let parameterAgentRaw = resolved.agent ?? hydratedSession.selectedAgent.rawValue
            let parameterModelRaw = resolved.model ?? hydratedSession.selectedModelRaw
            // Acquire metadata for the session's effective workspace (the composer's source),
            // not the repo root — a worktree-bound session may resolve a different OpenCode
            // config. A genuine resolution failure or cancellation propagates: silently falling
            // back to the repo root reintroduces the original mis-scope. Only an explicitly
            // absent binding falls back.
            let parameterWorkspacePath: String?
            do {
                parameterWorkspacePath = try agentModeVM.effectiveWorkspacePath(for: hydratedSession)
                    ?? workspace.repoPaths.first
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.invalidParams(
                    "Failed to resolve the session workspace for model parameter validation: \(error.localizedDescription)"
                )
            }
            let explicitModelParameterSelections = try await AgentMCPModelParameterSupport.resolve(
                value: args["model_parameters"],
                agent: AgentProviderKind(rawValue: parameterAgentRaw),
                modelRaw: parameterModelRaw,
                workspacePath: parameterWorkspacePath,
                oneShot: openCodeOneShotObservationProvider
            )
            // A role-label resume inherits the role's stored pin as a baseline. Explicit request
            // parameters override matching identities; a compound
            // model_id inherits nothing, because the resolver hands back no baseline for one — which
            // is why the merge needs no role check here.
            let modelParameterSelections = AgentMCPModelParameterSupport.merged(
                inherited: selection.modelParameterSelections,
                explicit: explicitModelParameterSelections
            )
            // Resume adopts the live session's existing control registration. Re-registering the
            // same persistent session expires in-flight waiters and splits poll state from the UI.
            #if DEBUG
                await test_resumeSetupBoundary?(false)
            #endif
            if !hadMatchingMCPControl {
                ownedActivation = try await agentModeVM.mcpActivateControlContext(
                    forTabID: target.tabID,
                    sessionID: sessionID,
                    originatingConnectionID: metadata.connectionID,
                    taskLabelKind: selection.taskLabelKind,
                    startPending: false,
                    requireInactiveRunState: hasExplicitConfigurationChange
                )
                try agentModeVM.requireCurrentMCPWorkspaceTarget(
                    target,
                    expectedWorkspaceID: workspace.id
                )
            }
            #if DEBUG
                await test_resumeSetupBoundary?(true)
            #endif
            try await agentModeVM.mcpConfigureSession(
                tabID: target.tabID,
                agentRaw: resolved.agent,
                modelRaw: resolved.model,
                reasoningEffortRaw: resolved.effort,
                modelParameterSelections: modelParameterSelections,
                requireInactiveRunState: hasExplicitConfigurationChange,
                expectedTarget: hasExplicitConfigurationChange ? expectedConfigurationTarget : nil,
                workspaceAuthority: .init(
                    target: target,
                    expectedWorkspaceID: workspace.id,
                    allowMatchingControlledSession: hadMatchingMCPControl
                )
            )
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
            try await bindCurrentRequestToTab(target.tabID, metadata)
            try agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
        } catch {
            // A run admitted during awaited setup owns its live context and tab.
            // Settle this request's captured target without tearing down that newer owner.
            if let current = agentModeVM.session(for: target.tabID, createIfNeeded: false),
               current.runState.isActive || current.persistentBindingTransitionToken() != expectedConfigurationTarget
            {
                if target.recoveryClaim != nil {
                    do {
                        try agentModeVM.requireCurrentAgentSessionLifecycleAdmission(target)
                        agentModeVM.mcpAcceptSessionTarget(target)
                    } catch {
                        _ = await agentModeVM.mcpDiscardSessionTarget(target)
                    }
                } else {
                    _ = await agentModeVM.mcpDiscardSessionTarget(target)
                }
                throw error
            }
            if !hadMatchingMCPControl {
                if let ownedActivation {
                    guard await agentModeVM.mcpDeactivateOwnedControlContext(
                        sessionID: sessionID,
                        expectedContext: ownedActivation
                    ) else { throw error }
                } else if agentModeVM.session(for: target.tabID, createIfNeeded: false)?.mcpControlContext != nil {
                    // Failed activation cleaned its own registration. A current
                    // context belongs to another attempt and must survive.
                    throw error
                }
            }
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw error
        }
        guard let session = agentModeVM.session(for: target.tabID, createIfNeeded: false) else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.internalError("Failed to hydrate resumed session.")
        }
        agentModeVM.mcpAcceptSessionTarget(target)
        let sessionName = targetWindow.workspaceManager.composeTab(with: target.tabID)?.name ?? "Agent Session"
        return .object(AgentManageSessionSummary.object(
            sessionID: sessionID,
            name: sessionName,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            parentSessionID: session.parentSessionID,
            isMCPOriginated: session.isMCPOriginated,
            modelParameterSelections: session.acpModelParameterSelections
        ))
    }

    private func executeStopSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.stop_session.")
        }
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let agentModeVM = targetWindow.agentModeViewModel
        guard let sessionID = try await agentModeVM.mcpResolveSessionID(reference: sessionReference, workspace: workspace) else {
            throw MCPError.invalidParams("Session '\(sessionReference)' was not found in the active workspace.")
        }
        try await AgentSessionTargetOperationGuard.require(
            operation: .manageStop,
            caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
            sessionID: sessionID,
            reference: sessionReference,
            agentModeVM: agentModeVM,
            workspace: workspace
        )

        guard let session = try agentModeVM.mcpSettledLiveSessionForStop(sessionID: sessionID) else {
            throw MCPError.invalidParams("Session '\(sessionReference)' is not currently live and cannot be stopped.")
        }
        let wasActive = session.runState.isActive
        if wasActive {
            await agentModeVM.cancelAgentRun(tabID: session.tabID, completion: .terminalPublished)
            await Task.yield()
        }

        let tabName = targetWindow.workspaceManager.composeTab(with: session.tabID)?.name ?? "Agent Session"
        var summary = AgentManageSessionSummary.object(
            sessionID: sessionID,
            name: tabName,
            lastModified: session.lastActivityAt,
            itemCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
            agentRaw: session.selectedAgent.rawValue,
            modelRaw: session.selectedModelRaw,
            stateRaw: session.runState.rawValue,
            isLive: true,
            modelParameterSelections: session.acpModelParameterSelections
        )
        summary["stop_requested"] = .bool(wasActive)
        return .object(summary)
    }

    private func executeCleanupSessions(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.cleanup_sessions.")
        }
        let agentModeVM = targetWindow.agentModeViewModel

        // Require explicit session IDs
        guard let sessionIDValues = args["session_ids"]?.arrayValue, !sessionIDValues.isEmpty else {
            throw MCPError.invalidParams("cleanup_sessions requires a non-empty `session_ids` array of session UUIDs to delete.")
        }
        guard sessionIDValues.count <= Self.maxCleanupSessionIDs else {
            throw MCPError.invalidParams(
                "cleanup_sessions accepts at most \(Self.maxCleanupSessionIDs) session_ids per call; received \(sessionIDValues.count). Split the request into bounded batches."
            )
        }
        var firstIndexBySessionID: [UUID: Int] = [:]
        var requestedIDs: [UUID] = []
        requestedIDs.reserveCapacity(sessionIDValues.count)
        for (index, value) in sessionIDValues.enumerated() {
            guard let raw = value.stringValue else {
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] must be a UUID string; received a non-string value."
                )
            }
            guard let sessionID = UUID(uuidString: raw) else {
                let preview = String(raw.prefix(64)).debugDescription + (raw.count > 64 ? "…" : "")
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] has invalid UUID value \(preview)."
                )
            }
            if let firstIndex = firstIndexBySessionID[sessionID] {
                throw MCPError.invalidParams(
                    "cleanup_sessions session_ids[\(index)] duplicates UUID \(sessionID.uuidString) from index \(firstIndex)."
                )
            }
            firstIndexBySessionID[sessionID] = index
            requestedIDs.append(sessionID)
        }

        // Collection operations authorize every target before any mutation or data return, so a
        // partially applied cleanup can never leak that one of the requested UUIDs exists.
        let cleanupCaller = await operationCaller(metadata: metadata, targetWindow: targetWindow)
        let deletionOrigin: AgentSessionDeletionOrigin = if case let .agentSession(callerID) = cleanupCaller {
            .agentCleanup(callerID)
        } else {
            .mcpClient()
        }
        /// Deletion is human-only unless the user explicitly enabled full access. Neither spawn
        /// provenance nor an ordinary scope/link can supply this exception. Check before lookup.
        func requireCurrentCleanupAuthority(for sessionID: UUID) async throws {
            let currentMetadata = await captureRequestMetadata()
            let currentCaller = await operationCaller(metadata: currentMetadata, targetWindow: targetWindow)
            try cleanupDependencies.checkCancellation()
            guard currentCaller == cleanupCaller,
                  currentMetadata.connectionID == metadata.connectionID,
                  targetWindow.workspaceManager.activeWorkspace?.id == workspace.id
            else { throw CleanupAuthorityFailure(subreason: "caller_or_workspace_changed") }
            switch currentCaller {
            case .administrativePrincipal: return
            case .unresolvedAgentRun:
                throw CleanupAuthorityFailure(subreason: "caller_routing_unresolved")
            case let .agentSession(callerID):
                guard sessionID != callerID else { throw CleanupAuthorityFailure(subreason: "self_target") }
                guard OverseerAuthorizationEngine.current.authorizesAgentCleanup(
                    caller: currentCaller, targetSessionID: sessionID
                ) else {
                    throw CleanupAuthorityFailure(subreason: "human_only_operation")
                }
                guard metadata.connectionID != nil else {
                    throw CleanupAuthorityFailure(subreason: "caller_routing_unresolved")
                }
            }
        }
        /// Re-prove agent authority at disk commit, after admission/writer draining can suspend.
        func destructiveCommitFence(for sessionID: UUID) -> (@Sendable () async -> Bool)? {
            guard case .agentSession = cleanupCaller else { return nil }
            return { @MainActor in
                do {
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    return true
                } catch {
                    return false
                }
            }
        }
        /// Synchronous target fence AFTER the final authority hop. In particular, the tab named
        /// before that hop must not have rebound to another session (possibly the caller itself).
        func requireInactiveCleanupTarget(_ sessionID: UUID, openTabID: UUID? = nil) throws {
            if let openTabID {
                guard targetWindow.workspaceManager.modelRoutingTab(workspaceID: workspace.id, tabID: openTabID)?.activeAgentSessionID == sessionID,
                      agentModeVM.sessions[openTabID].map({ $0.activeAgentSessionID == sessionID }) ?? true
                else { throw CleanupAuthorityFailure(subreason: "target_binding_changed") }
            }
            let live: AgentModeViewModel.TabSession?
            do { live = try agentModeVM.authoritativeLiveSession(for: sessionID) }
            catch { throw CleanupAuthorityFailure(subreason: "target_state_unresolved") }
            if let live {
                let active = agentModeVM.mcpRuntime.mcpSnapshot(for: live).map { !$0.status.isTerminal }
                    ?? (live.runState.isActive || live.mcpFollowUpRunPending || live.pendingSupersedingTurnCompletions > 0)
                guard !active else { throw CleanupAuthorityFailure(subreason: "skipped_active") }
            }
        }
        var cancelledBeforeLookup = false
        do {
            for sessionID in requestedIDs {
                try await requireCurrentCleanupAuthority(for: sessionID)
            }
        } catch let failure as CleanupAuthorityFailure {
            let callerID: UUID? = if case let .agentSession(id) = cleanupCaller { id } else { nil }
            return AgentManageCleanupDiagnostics.preflightRefused(
                reason: failure.subreason, requestedIDs: requestedIDs, callerID: callerID
            )
        } catch is CancellationError {
            cancelledBeforeLookup = true
        }

        #if DEBUG
            let cleanupStartMS = perfRecorder.timestampMSIfEnabled()
            var debugOpenDeletedCount = 0
            var debugPersistedDeletedCount = 0
        #endif
        var deletedSessions: [[String: Value]] = []
        var skippedSessions: [[String: Value]] = []
        var unprocessedSessions: [[String: Value]] = []
        var wasCancelled = false

        for (index, sessionID) in requestedIDs.enumerated() {
            do {
                if cancelledBeforeLookup { throw CancellationError() }
                try cleanupDependencies.checkCancellation()
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_processing")
                    ]
                }

                break
            }

            let candidate: CleanupSessionCandidate?
            do {
                if let liveSession = try agentModeVM.authoritativeLiveSession(for: sessionID) {
                    let snapshotStatus = agentModeVM.mcpRuntime.mcpSnapshot(for: liveSession)?.status
                    let isEffectivelyActive = snapshotStatus.map { !$0.isTerminal }
                        ?? (
                            liveSession.runState.isActive
                                || liveSession.mcpFollowUpRunPending
                                || liveSession.pendingSupersedingTurnCompletions > 0
                        )
                    candidate = CleanupSessionCandidate(
                        sessionID: sessionID,
                        name: targetWindow.workspaceManager.composeTab(with: liveSession.tabID)?.name ?? "Agent Session",
                        tabID: liveSession.tabID,
                        isLive: true,
                        isMCPOriginated: liveSession.isMCPOriginated,
                        runStateRaw: liveSession.runState.rawValue,
                        isEffectivelyActive: isEffectivelyActive
                    )
                } else {
                    #if DEBUG
                        let persistedLoadStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    let meta = try await cleanupDependencies.loadPersistedMetadata(sessionID, workspace)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.loadPersistedMeta",
                            startMS: persistedLoadStartMS,
                            fields: [
                                "workspaceID": workspace.id.uuidString,
                                "sessionID": sessionID.uuidString,
                                "found": String(meta != nil)
                            ]
                        )
                    #endif
                    if let meta {
                        let runState = meta.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))
                        candidate = CleanupSessionCandidate(
                            sessionID: sessionID,
                            name: meta.name,
                            tabID: meta.composeTabID,
                            isLive: false,
                            isMCPOriginated: meta.isMCPOriginated,
                            runStateRaw: meta.lastRunState,
                            isEffectivelyActive: runState?.isActive == true
                        )
                    } else {
                        candidate = nil
                    }
                }
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_mutation")
                    ]
                }

                break
            } catch {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string("Unknown"),
                    "reason": .string("resolution_failed"),
                    "message": .string(error.localizedDescription)
                ])

                continue
            }

            do {
                try cleanupDependencies.checkCancellation()
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_mutation")
                    ]
                }

                break
            }

            do {
                try await requireCurrentCleanupAuthority(for: sessionID)
            } catch let failure as CleanupAuthorityFailure {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString), "reason": .string(failure.subreason)
                ])
                continue
            } catch is CancellationError {
                wasCancelled = true
                unprocessedSessions = requestedIDs[index...].map {
                    ["session_id": .string($0.uuidString), "reason": .string("cancelled_before_mutation")]
                }
                break
            }

            guard let candidate else {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string("Unknown"),
                    "reason": .string("already_absent")
                ])
                continue
            }

            guard candidate.isMCPOriginated || OverseerAuthorizationEngine.current.permitsAgentDeletingUnoriginatedSessions(caller: cleanupCaller) else {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("not_mcp_originated")
                ])
                continue
            }

            if candidate.isEffectivelyActive {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("skipped_active")
                ])
                continue
            }

            var usedOpenTabAuthority = false
            var mutationStarted = false
            var durableDeletionCommitted = false
            var providerCleanupOutcome: ProviderConversationCleanupOutcome?
            // Bracket injectable deletion dependencies too; duplicate commit cannot reopen a tombstone.
            var deletionAttempt: AgentSessionDeletionRegistry.AttemptToken?
            do {
                let attempt = try await AgentSessionDurableDeletionReporter
                    .beginDurableDeletion(sessionID: sessionID, origin: deletionOrigin)
                deletionAttempt = attempt
                let openTabID = candidate.tabID.flatMap { tabID -> UUID? in
                    guard targetWindow.workspaceManager.activeWorkspace?.id == workspace.id,
                          workspace.composeTabs.contains(where: { $0.id == tabID })
                    else { return nil }
                    let liveSessionID = agentModeVM.sessions[tabID]?.activeAgentSessionID
                    let liveBindingMatches = liveSessionID == sessionID
                    let hasDifferentLiveBinding = liveSessionID != nil && liveSessionID != sessionID
                    let workspaceBindingMatches = targetWindow.workspaceManager.activeAgentSessionID(
                        forTabID: tabID,
                        inWorkspaceID: workspace.id
                    ) == sessionID
                    return !hasDifferentLiveBinding && (liveBindingMatches || workspaceBindingMatches) ? tabID : nil
                }
                if let openTabID {
                    usedOpenTabAuthority = true
                    #if DEBUG
                        let deleteOpenStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    try requireInactiveCleanupTarget(sessionID, openTabID: openTabID)
                    mutationStarted = true
                    providerCleanupOutcome = try await AgentSessionDataService.destructiveCommitFence.withValue(destructiveCommitFence(for: sessionID)) {
                        try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(deletionOrigin) {
                            try await cleanupDependencies.deleteOpenSession(agentModeVM, openTabID, workspace)
                        }
                    }
                    durableDeletionCommitted = true
                    await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.deleteOpen",
                            startMS: deleteOpenStartMS,
                            tabID: openTabID,
                            fields: [
                                "sessionID": sessionID.uuidString,
                                "tabID": openTabID.uuidString
                            ]
                        )
                    #endif
                    #if DEBUG
                        debugOpenDeletedCount += 1
                    #endif
                } else {
                    let persistedSession = try await cleanupDependencies.loadPersistedSession(sessionID, workspace)
                    try cleanupDependencies.checkCancellation()
                    #if DEBUG
                        let deletePersistedStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    try requireInactiveCleanupTarget(sessionID)
                    mutationStarted = true
                    try await AgentSessionDataService.destructiveCommitFence.withValue(destructiveCommitFence(for: sessionID)) {
                        try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(deletionOrigin) {
                            try await cleanupDependencies.deletePersistedSession(sessionID, workspace)
                        }
                    }
                    durableDeletionCommitted = true
                    await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.deletePersisted",
                            startMS: deletePersistedStartMS,
                            fields: ["sessionID": sessionID.uuidString]
                        )
                        debugPersistedDeletedCount += 1
                    #endif
                    #if DEBUG
                        let finalizeStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    let affectedTabCount = await cleanupDependencies.finalizePersistedReferences(
                        agentModeVM,
                        sessionID,
                        workspace.id
                    )
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.finalize",
                            startMS: finalizeStartMS,
                            fields: [
                                "sessionID": sessionID.uuidString,
                                "knownTabCount": "0",
                                "affectedTabCount": String(affectedTabCount)
                            ]
                        )
                    #endif
                    if let persistedSession {
                        providerCleanupOutcome = await agentModeVM.cleanupProviderConversationForPersistedAgentSession(persistedSession)
                    }
                }
                var cancelledAfterCommittedDeletion = providerCleanupOutcome?.isCancelled == true
                if !cancelledAfterCommittedDeletion {
                    do {
                        try cleanupDependencies.checkCancellation()
                    } catch is CancellationError {
                        cancelledAfterCommittedDeletion = true
                    }
                }
                var deletedSession: [String: Value] = [
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "durable": .bool(true)
                ]
                if let providerCleanupOutcome {
                    var cleanupObject: [String: Value] = [
                        "status": .string(providerCleanupOutcome.status)
                    ]
                    if let message = providerCleanupOutcome.message {
                        cleanupObject["message"] = .string(message)
                    }
                    deletedSession["provider_cleanup"] = .object(cleanupObject)
                }
                deletedSessions.append(deletedSession)
                if cancelledAfterCommittedDeletion {
                    wasCancelled = true
                    let remainingIDs = requestedIDs.dropFirst(index + 1)
                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_committed_deletion")
                        ]
                    }

                    break
                }
            } catch let failure as CleanupAuthorityFailure {
                if let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString), "reason": .string(failure.subreason)
                ])
            } catch is AgentSessionDestructiveCommitRefused {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append(AgentManageCleanupDiagnostics.commitRefusedItem(sessionID: sessionID, name: candidate.name))
            } catch let error as AgentSessionDeletionRegistry.AdmissionError {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("scope_persistence_unavailable"),
                    "message": .string(error.localizedDescription),
                    "durable": .bool(false)
                ])

            } catch is CancellationError {
                wasCancelled = true
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                let remainingIDs = requestedIDs.dropFirst(index + 1)
                if durableDeletionCommitted {
                    var deletedSession: [String: Value] = [
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "durable": .bool(true)
                    ]
                    if let providerCleanupOutcome {
                        var cleanupObject: [String: Value] = [
                            "status": .string(providerCleanupOutcome.status)
                        ]
                        if let message = providerCleanupOutcome.message {
                            cleanupObject["message"] = .string(message)
                        }
                        deletedSession["provider_cleanup"] = .object(cleanupObject)
                    }
                    deletedSessions.append(deletedSession)
                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_committed_deletion")
                        ]
                    }
                } else if mutationStarted {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("mutation_cancelled"),
                        "durable": .bool(false),
                        "mutation_started": .bool(true)
                    ])

                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_mutation_started")
                        ]
                    }
                } else {
                    let unprocessedIDs = [sessionID] + remainingIDs
                    unprocessedSessions = unprocessedIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_before_mutation")
                        ]
                    }
                }

                break
            } catch {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                if durableDeletionCommitted {
                    deletedSessions.append([
                        "session_id": .string(sessionID.uuidString), "name": .string(candidate.name),
                        "durable": .bool(true), "reason": .string("local_cleanup_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                } else if usedOpenTabAuthority {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("delete_failed"),
                        "message": .string(error.localizedDescription),
                        "durable": .bool(false),
                        "local_cleanup_completed": .bool(false)
                    ])
                } else if mutationStarted {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("delete_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                } else {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("resolution_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                }
            }
        }

        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.sessions.execute",
                startMS: cleanupStartMS,
                fields: [
                    "requested": String(sessionIDValues.count),
                    "validRequested": String(requestedIDs.count),
                    "deleted": String(deletedSessions.count),
                    "skipped": String(skippedSessions.count),
                    "unprocessed": String(unprocessedSessions.count),
                    "cancelled": String(wasCancelled),
                    "openDeleted": String(debugOpenDeletedCount),
                    "persistedDeleted": String(debugPersistedDeletedCount)
                ]
            )
        #endif
        return AgentManageCleanupDiagnostics.response(
            deletedSessions: deletedSessions, skippedSessions: skippedSessions,
            unprocessedSessions: unprocessedSessions, requestedIDs: requestedIDs, wasCancelled: wasCancelled
        )
    }

    private struct CleanupAuthorityFailure: Error {
        let subreason: String
    }

    static func listWorkflows(
        _ catalog: [AgentWorkflowDefinition],
        routeToolSupport: MCPRouteToolSupport = MCPIndependentHostCapabilities.independentRouteToolSupport,
        sessionPolicy: AgentWorkflowAvailability.SessionPolicy = .init(),
        disabledToolNames: Set<String>
    ) -> Value {
        let enabled = ServerNetworkManager.shared.toolsGloballyEnabled
        let workflows = catalog.filter {
            AgentWorkflowAvailability.evaluate(
                $0.builtInWorkflow,
                routeToolSupport: routeToolSupport, sessionPolicy: sessionPolicy,
                disabledToolNames: disabledToolNames,
                isMCPEnabled: enabled
            ) == .available
        }.map { workflow in
            Value.object([
                "id": .string(workflow.id),
                "name": .string(workflow.displayName),
                "source": .string(workflow.isBuiltIn ? "built_in" : "custom"),
                "icon": .string(workflow.iconName),
                "description": workflow.descriptionText.map(Value.string) ?? .null,
                "tooltip": workflow.tooltipText.map(Value.string) ?? .null
            ])
        }
        return .object([
            "workflows": .array(workflows)
        ])
    }

    private func resolveTranscript(
        reference: String,
        workspace: WorkspaceModel,
        agentModeVM: AgentModeViewModel
    ) async throws -> (sessionID: UUID, parentSessionID: UUID?, name: String?, transcript: AgentTranscript) {
        let normalizedReference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let referenceUUID = UUID(uuidString: normalizedReference)
        if let referenceUUID,
           let liveSession = try agentModeVM.authoritativeLiveSession(for: referenceUUID),
           let sessionID = liveSession.activeAgentSessionID
        {
            let hydrated = await agentModeVM.ensureSessionReady(tabID: liveSession.tabID)
            let liveName = agentModeVM.sessionIndex[sessionID]?.name
            return (sessionID, hydrated.parentSessionID, liveName, hydrated.transcript)
        }
        guard let persisted = try await AgentSessionDataService.shared.loadAgentSession(reference: reference, for: workspace) else {
            throw MCPError.invalidParams("Session '\(reference)' was not found in the active workspace.")
        }
        return (persisted.id, persisted.parentSessionID, persisted.name, persisted.transcript ?? .empty)
    }

    private func resolveHandoffSession(
        reference: String,
        workspace: WorkspaceModel,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel
    ) async throws -> HandoffSessionInfo {
        let normalizedReference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let referenceUUID = UUID(uuidString: normalizedReference)
        if let referenceUUID,
           let liveSession = try agentModeVM.authoritativeLiveSession(for: referenceUUID),
           let sessionID = liveSession.activeAgentSessionID
        {
            let hydrated = await agentModeVM.ensureSessionReady(tabID: liveSession.tabID)
            let liveName = targetWindow.workspaceManager.composeTab(with: hydrated.tabID)?.name
                ?? agentModeVM.sessionIndex[sessionID]?.name
                ?? "Agent Session"
            return HandoffSessionInfo(
                sessionID: sessionID,
                parentSessionID: hydrated.parentSessionID,
                name: liveName,
                transcript: hydrated.transcript,
                sourceTabID: hydrated.tabID,
                sourceTabName: liveName,
                sourceAgentName: hydrated.selectedAgent.displayName,
                sourceModelName: agentModeVM.modelDisplayName(
                    rawModel: hydrated.selectedModelRaw,
                    agentKind: hydrated.selectedAgent
                ),
                isLive: true
            )
        }

        guard let persisted = try await AgentSessionDataService.shared.loadAgentSession(reference: reference, for: workspace) else {
            throw MCPError.invalidParams("Session '\(reference)' was not found in the active workspace.")
        }
        let agentKind = persisted.agentKind.flatMap { AgentProviderKind(rawValue: $0) }
        let agentName = agentKind?.displayName
            ?? persisted.agentKind?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "Agent"
        let modelRaw = persisted.agentModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModelRaw = modelRaw?.isEmpty == false ? modelRaw! : AgentModel.defaultModel.rawValue
        let modelName: String = {
            guard let agentKind else { return modelRaw?.isEmpty == false ? modelRaw! : "unknown model" }
            return agentModeVM.modelDisplayName(
                rawModel: effectiveModelRaw,
                agentKind: agentKind
            )
        }()
        let transcript = persisted.transcript
            ?? AgentTranscriptIO.importLegacyItems(persisted.items.map { $0.toItem() })
        let sourceTabName = persisted.composeTabID.flatMap { targetWindow.workspaceManager.composeTab(with: $0)?.name }
            ?? persisted.name
        return HandoffSessionInfo(
            sessionID: persisted.id,
            parentSessionID: persisted.parentSessionID,
            name: persisted.name,
            transcript: transcript,
            sourceTabID: nil,
            sourceTabName: sourceTabName,
            sourceAgentName: agentName,
            sourceModelName: modelName,
            isLive: false
        )
    }

    private func parseBool(_ value: Value?, name: String, defaultValue: Bool) throws -> Bool {
        guard let value else { return defaultValue }
        guard let parsed = AgentMCPToolHelpers.parseBool(value) else {
            throw MCPError.invalidParams("\(name) must be a boolean value.")
        }
        return parsed
    }

    static func clampedInt(
        _ value: Value?,
        name: String,
        defaultValue: Int,
        minValue: Int,
        maxValue: Int
    ) throws -> Int {
        guard let value else { return defaultValue }
        let parsed: Int? = switch value {
        case let .int(intValue):
            intValue
        case let .double(doubleValue):
            // Reached before target authorization, so a bad literal from any caller must clamp
            // rather than trap: out-of-`Int`-range JSON numerals decode as `.double`.
            AgentMCPToolHelpers.saturatingInt(fromDouble: doubleValue)
        case let .string(stringValue):
            Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            nil
        }
        guard let parsed else {
            throw MCPError.invalidParams("\(name) must be an integer.")
        }
        return min(max(parsed, minValue), maxValue)
    }

    /// Resolves agent, model, and reasoning effort from pre-resolved selection + raw args.
    private func resolvedModelAndEffort(
        agentRaw: String?,
        modelRaw: String?,
        args: [String: Value]
    ) -> (agent: String?, model: String?, effort: String?) {
        let explicitEffort = normalizedString(args["reasoning_effort"])
        if let explicitEffort {
            return (agentRaw, modelRaw, explicitEffort)
        }
        let extracted = AgentExternalMCPRunStarter.extractReasoningEffort(from: modelRaw)
        return (agentRaw, extracted.model, extracted.effort)
    }

    // MARK: - Delegated helpers (via AgentMCPToolHelpers)

    private func requireNonEmptyString(_ value: Value?, name: String) throws -> String {
        try AgentMCPToolHelpers.requireNonEmptyString(value, name: name)
    }

    private func normalizedString(_ value: Value?) -> String? {
        AgentMCPToolHelpers.normalizedString(value)
    }
}
