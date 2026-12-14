import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// A managed lane can be retired while its workspace has no presenter. A command owns the
/// live incarnation. The workspace authority owns the active-to-archived carrier transition.
@MainActor
struct AgentSessionLaneRetirement {
    private struct Plan {
        let baseline: DomainWorkspaceSnapshot
        let inventory: DomainWorkspaceCatalogSnapshot
        let workspace: WorkspaceModel
        let targets: Set<AgentSessionLaneArchiveTarget>
        let editorTabs: [UUID: ComposeTabState]
        let disk: [AgentSessionLaneChildRetirementRecord]
        let descendants: Set<UUID>
        let writers: [AgentSessionRuntimeStore.Writer]
    }

    private enum ArchiveOutcome {
        case archived
        case newerWorkspaceRevision
        case refused
    }

    let command: AgentSessionRuntimeStore.Command
    let host: AgentSessionRuntimeHost
    private let activation: AgentSessionHostWorkspaceActivation
    private let reservePresentation: @MainActor (Set<UUID>) -> Bool
    private let editorsMatch: @MainActor ([UUID: ComposeTabState]) -> Bool

    init?(
        runtime: AgentSessionLinkExecutionRuntime, endpoint: DomainAgentSessionLinkEndpointIdentity,
        reservePresentation: @escaping @MainActor (Set<UUID>) -> Bool,
        editorsMatch: @escaping @MainActor ([UUID: ComposeTabState]) -> Bool
    ) {
        guard let command = runtime.admit(endpoint: endpoint),
              let host = command.writer.scope.executableHost,
              let activation = host.workspaceActivation,
              activation.key.owner.workspaceID == endpoint.workspaceID
        else { return nil }
        self.command = command
        self.host = host
        self.activation = activation
        self.reservePresentation = reservePresentation
        self.editorsMatch = editorsMatch
    }

    var isReady: Bool {
        command.isCurrent && ownsWorkspace && Self.isQuiescent(command.writer.session, in: host.scope)
    }

    private var ownsWorkspace: Bool {
        activation.owns(scope: host.scope, route: host.route) && !host.scope.isRetiring && !Task.isCancelled
    }

    static func isQuiescent(_ session: AgentTabSession, in scope: AgentSessionRuntimeStore.Scope) -> Bool {
        scope.settlement(for: session).canJoinHostDrain
    }

    static func liveChildRecords(in scope: AgentSessionRuntimeStore.Scope) -> [AgentSessionLaneChildRetirementRecord] {
        scope.liveLaneChildRetirementRecords()
    }

    func hasBlockingPersistedDescendant(live: @MainActor () -> [AgentSessionLaneChildRetirementRecord]) async -> Bool {
        let catalog = await activation.authority.snapshot()
        guard ownsWorkspace, let disk = try? await persistedChildRecords(catalog), ownsWorkspace else { return true }
        return AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
            of: command.identity.sessionID,
            in: AgentSessionLaneChildRetirementRecord.merge(live: live(), persisted: disk)
        )
    }

    func run(
        commit: Bool, live: @escaping @MainActor () -> [AgentSessionLaneChildRetirementRecord],
        isStillRetirable: @escaping @MainActor () -> Bool,
        didArchive: @MainActor (WorkspaceModel, [StashedTab], UInt64) -> Void,
        retireDedicatedHost: @MainActor (AgentSessionRuntimeHost, UUID) -> Void
    ) async -> Bool {
        for _ in 0 ..< 3 {
            guard isReady, isStillRetirable(), let plan = await prepare(live: live, isStillRetirable: isStillRetirable) else { return false }
            guard commit else { return true }
            switch await archive(
                plan, live: live, isStillRetirable: isStillRetirable,
                didArchive: didArchive, retireDedicatedHost: retireDedicatedHost
            ) {
            case .archived: return true
            case .refused: return false
            case .newerWorkspaceRevision: continue
            }
        }
        return false
    }

    private func prepare(
        live: @MainActor () -> [AgentSessionLaneChildRetirementRecord],
        isStillRetirable: @MainActor () -> Bool
    ) async -> Plan? {
        let catalog = await activation.authority.snapshot()
        let workspaceID = command.identity.workspaceID
        let sessionID = command.identity.sessionID
        guard isReady, isStillRetirable(),
              let baseline = catalog.workspaces.first(where: { $0.document.workspaceID == workspaceID }),
              baseline.health.acceptsMutations, !baseline.document.metadata.isEphemeral,
              let origin = activation.workspaceLease?.snapshot, baseline.hasSamePlacement(as: origin),
              let disk = try? await persistedChildRecords(catalog)
        else { return nil }
        let records = AgentSessionLaneChildRetirementRecord.merge(live: live(), persisted: disk)
        guard !AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(of: sessionID, in: records) else { return nil }
        let descendants = AgentSessionLaneChildRetirementRecord.descendantIDs(of: sessionID, in: records)
        let ids = descendants.union([sessionID])
        let exact = AgentSessionLaneArchiveTarget(workspaceID: workspaceID, tabID: command.writer.session.tabID, sessionID: sessionID)
        guard let targets = Self.carrierTargets(ids, in: catalog, workspaceID: workspaceID),
              targets.contains(exact) else { return nil }
        let tabIDs = Set(targets.map(\.tabID))
        // Reserve every archive target before a required save can suspend. An unrelated tab may
        // stay presented or change selection without interfering with the archive.
        guard isReady, isStillRetirable(), reservePresentation(tabIDs) else { return nil }

        var writers: [AgentSessionRuntimeStore.Writer] = []
        let store = AgentSessionRuntimeStore.shared
        for target in targets {
            switch store.resolveWriter(sessionID: target.sessionID, expectedWorkspaceID: workspaceID) {
            case let .unique(writer):
                guard writer.session.tabID == target.tabID, writer.scope.executableHost != nil,
                      Self.isQuiescent(writer.session, in: writer.scope),
                      case .success = await writer.scope.persistence.flushSaveRequired(writer: writer)
                else { return nil }
                writers.append(writer)
            case .unavailable(.absent):
                guard target != exact else { return nil }
            case .unavailable, .conflicting:
                return nil
            }
        }
        // Required transcript saves can overlap an ordinary workspace save. Rebuild from the
        // latest document once the carrier identities and workspace placement still match.
        let latest = await activation.authority.snapshot()
        guard let rebased = latest.workspaces.first(where: { $0.document.workspaceID == workspaceID }),
              rebased.health.acceptsMutations, rebased.hasSamePlacement(as: baseline),
              Self.sameStorage(in: latest, as: catalog), await canCheckDescendants(in: latest),
              Self.carrierTargets(ids, in: latest, workspaceID: workspaceID) == targets,
              let workspace = try? await WorkspaceFileDecodeCache.shared.documentPreparation
              .decode([rebased]).models[workspaceID],
              workspace.id == workspaceID, !workspace.composeTabsDecodeWasLossy,
              isReady, isStillRetirable(), reservePresentation(tabIDs)
        else { return nil }
        let archiveRows = workspace.composeTabs.filter { tabIDs.contains($0.id) }
        let editorTabs = Dictionary(archiveRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard archiveRows.count == tabIDs.count, editorTabs.count == tabIDs.count, editorsMatch(editorTabs) else { return nil }
        let plan = Plan(
            baseline: rebased, inventory: latest, workspace: workspace, targets: targets, editorTabs: editorTabs,
            disk: disk, descendants: descendants, writers: writers
        )
        return Self.writersStillMatch(plan) ? plan : nil
    }

    private static func carrierTargets(
        _ sessionIDs: Set<UUID>, in catalog: DomainWorkspaceCatalogSnapshot, workspaceID: UUID
    ) -> Set<AgentSessionLaneArchiveTarget>? {
        var targets: Set<AgentSessionLaneArchiveTarget> = []
        var seenSessions: Set<UUID> = []
        var seenTabs: Set<UUID> = []
        for entry in catalog.workspaces {
            for carrier in entry.document.metadata.agentIdentityClaims where carrier.location == .composed {
                guard let id = carrier.activeAgentSessionID, sessionIDs.contains(id) else { continue }
                guard entry.document.workspaceID == workspaceID,
                      seenSessions.insert(id).inserted, seenTabs.insert(carrier.tabID).inserted
                else { return nil }
                targets.insert(.init(workspaceID: workspaceID, tabID: carrier.tabID, sessionID: id))
            }
        }
        return targets
    }

    private func archive(
        _ plan: Plan, live: @escaping @MainActor () -> [AgentSessionLaneChildRetirementRecord],
        isStillRetirable: @escaping @MainActor () -> Bool,
        didArchive: @MainActor (WorkspaceModel, [StashedTab], UInt64) -> Void,
        retireDedicatedHost: @MainActor (AgentSessionRuntimeHost, UUID) -> Void
    ) async -> ArchiveOutcome {
        let tabIDs = Set(plan.targets.map(\.tabID))
        var projected = plan.workspace
        let archived = projected.composeTabs.filter { tabIDs.contains($0.id) }.map { StashedTab(tab: $0) }
        guard Set(archived.map(\.tab.id)) == tabIDs, archived.count == tabIDs.count,
              !projected.stashedTabs.contains(where: { tabIDs.contains($0.tab.id) })
        else { return .refused }
        projected.composeTabs.removeAll { tabIDs.contains($0.id) }
        projected.stashedTabs.append(contentsOf: archived)
        projected.normalizeComposeTabInvariants()
        projected.dateModified = Date()
        let authority = activation.authority
        guard let document = try? await WorkspaceFileDecodeCache.shared.documentPreparation.document(
            for: projected, fileURL: plan.baseline.document.fileURL
        ) else { return .refused }

        let admission = AgentSessionRuntimeStore.shared.makeLaneArchiveAdmission(plan.targets)
        defer { admission.release() }
        let origin = DomainCommandOrigin.appMCP(connectionID: nil)
        let working = await authority.store.replaceWorkingAgentCarrier(
            document: document, workspaceRevision: plan.baseline.revisions.workingRevision,
            origin: origin, operationID: UUID(), validatesOrigin: { @MainActor in
                let current = await authority.snapshot()
                guard Self.sameStorage(in: current, as: plan.inventory),
                      await canCheckDescendants(in: current),
                      Self.carrierTargets(plan.descendants.union([command.identity.sessionID]), in: current, workspaceID: command.identity.workspaceID) == plan.targets,
                      ownsWorkspace, Self.writersStillMatch(plan), reservePresentation(tabIDs),
                      editorsMatch(plan.editorTabs)
                else { return false }
                let records = AgentSessionLaneChildRetirementRecord.merge(live: live(), persisted: plan.disk)
                let sessionID = command.identity.sessionID
                guard !AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(of: sessionID, in: records),
                      AgentSessionLaneChildRetirementRecord.descendantIDs(of: sessionID, in: records) == plan.descendants
                else { return false }
                if admission.isHeld { return true }
                return isReady && isStillRetirable() && admission.acquire()
            }
        )
        if working.errorCode == .stateConflict, working.diagnostic == "workspace_revision_mismatch" {
            return .newerWorkspaceRevision
        }
        guard working.errorCode == nil, [.applied, .unchanged, .deduplicated].contains(working.disposition),
              (working.resultingDigest ?? working.workspace?.document.contentDigest) == document.contentDigest,
              let revision = working.after ?? working.workspace?.revisions else { return .refused }

        didArchive(projected, archived, revision.workingRevision)
        for writer in plan.writers where writer.ownsPersistentClaim {
            guard let runtimeHost = writer.scope.executableHost else { continue }
            await runtimeHost.workspaceActivation?.releaseArchivedSessionWorktreeOwnership(writer)
            runtimeHost.beginCommittedLaneArchive(writer, retireDedicatedHost: retireDedicatedHost)
        }
        // The working journal already owns the archive. If the workspace was dirty, leave the
        // unrelated working edits on their original save schedule.
        if plan.baseline.revisions.dirtyRevision == nil {
            _ = try? await authority.saveFailClosed(
                document, expectedWorkspaceRevision: revision.workingRevision,
                expectedContentDigest: document.contentDigest, origin: origin
            )
        }
        return .archived
    }

    private static func writersStillMatch(_ plan: Plan) -> Bool {
        let admitted = Dictionary(uniqueKeysWithValues: plan.writers.map { ($0.identity.sessionID, $0.identity) })
        return plan.targets.allSatisfy { target in
            switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: target.sessionID, expectedWorkspaceID: target.workspaceID) {
            case let .unique(writer):
                admitted[target.sessionID] == writer.identity && isQuiescent(writer.session, in: writer.scope)
            case .unavailable(.absent):
                admitted[target.sessionID] == nil
            case .unavailable, .conflicting:
                false
            }
        }
    }

    /// A recovered peer or a relocated storage directory was not covered by the disk scan.
    /// Changes to tab selection or document revisions alone do not invalidate it.
    private static func sameStorage(in current: DomainWorkspaceCatalogSnapshot, as scanned: DomainWorkspaceCatalogSnapshot) -> Bool {
        guard current.runtimeIdentity == scanned.runtimeIdentity,
              current.unavailableWorkspaceIDs == scanned.unavailableWorkspaceIDs,
              current.workspaces.count == scanned.workspaces.count else { return false }
        let placements = Dictionary(uniqueKeysWithValues: scanned.workspaces.map { ($0.document.workspaceID, $0) })
        return current.workspaces.allSatisfy { entry in
            guard let previous = placements[entry.document.workspaceID] else { return false }
            return entry.hasSamePlacement(as: previous)
        }
    }

    private func canCheckDescendants(in catalog: DomainWorkspaceCatalogSnapshot) async -> Bool {
        let workspaceID = command.identity.workspaceID
        guard catalog.isBootstrapped, !catalog.unavailableWorkspaceIDs.contains(workspaceID),
              catalog.workspaces.contains(where: { $0.document.workspaceID == workspaceID && $0.health.acceptsMutations })
        else { return false }
        return await activation.authority.store.unavailableSessionStorageIsAbsent(for: catalog.unavailableWorkspaceIDs)
    }

    private func persistedChildRecords(_ catalog: DomainWorkspaceCatalogSnapshot) async throws -> [AgentSessionLaneChildRetirementRecord] {
        guard await canCheckDescendants(in: catalog) else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        var records: [AgentSessionLaneChildRetirementRecord] = []
        for entry in catalog.workspaces {
            let metadata = entry.document.metadata
            let workspace = WorkspaceModel(
                id: metadata.workspaceID, name: metadata.name, repoPaths: [],
                customStoragePath: metadata.customStoragePath, ephemeralFlag: metadata.isEphemeral
            )
            try await records.append(contentsOf: AgentSessionDataService.shared.persistedChildRetirementRecords(workspace: workspace))
        }
        return records
    }
}
