import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Exact resource ownership for one visible activation. This retains existing authorities and
/// their leases; it does not mirror the workspace catalog or elect a session writer.
@MainActor
final class AgentSessionHostWorkspaceActivation {
    let gitArtifactAdvertisements = MCPGitArtifactAdvertisementRegistry()
    #if DEBUG
        var test_beforeGitArtifactAdvertisement: (@MainActor () async -> Void)?
    #endif

    struct Key: Equatable {
        let windowID: Int
        let owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
    }

    let key: Key
    let authority: DomainWorkspaceAuthorityClient
    let activations: AgentWorkspaceSessionIndexStore
    var linkCensus: AgentSessionLinkCensusObservation? {
        didSet {
            if let oversightWorkingRevision {
                linkCensus?.acceptTabs(oversightClaims, revision: oversightWorkingRevision, workspace: censusWorkspace, attaching: true)
            }
        }
    }

    private let resources: AgentHostWorkspaceResources
    private let settings: APISettingsRuntimeLease
    private let savedTarget: AgentSavedSessionTargetLoader.Target?
    private let retainedChildSessionID: UUID?
    var retainedCarrierSessionID: UUID? {
        savedCarrierSessionID ?? retainedChildSessionID
    }

    var savedCarrierSessionID: UUID? {
        savedTarget?.entry.id
    }

    func releaseArchivedSessionWorktreeOwnership(_ writer: AgentSessionRuntimeStore.Writer) async {
        guard writer.scope.executableHost?.workspaceActivation === self else { return }
        let sessionID = writer.identity.sessionID
        let files = resources.files
        guard let token = await files.currentSessionWorktreeOwnershipToken(ownerID: sessionID),
              writer.ownsPersistentClaim else { return }
        _ = await files.releaseSessionWorktreeOwnership(ifOwnedBy: token)
    }

    private(set) var savedTitle: String?
    private var savedPrompt: (text: String, clearsOverride: Bool)?
    private(set) var savedContextRevision: UInt64 = 0
    private var savedSelection: StoredSelection?
    private var hostContextWritesByTabID: [UUID: AgentSessionLifecycleAuthority.HostContextWrites] = [:]
    private var advertisedGitRootRetentions: [UUID: WorkspaceFileContextStore.RootRetention] = [:]
    private(set) var workspaceLease: AgentHostWorkspaceResources.Lease?

    /// Display data belongs to this activation, not to whichever window presents it now.
    /// Seed once from canonical metadata and apply point updates at workspace publication.
    private struct OversightTabTitle: Equatable {
        let sessionID: UUID?
        let name: String
    }

    private var oversightTabTitles: [UUID: OversightTabTitle] = [:]

    func oversightTitle(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> String? {
        oversightTitle(tabID: endpoint.tabID, sessionID: endpoint.sessionID)
    }

    func oversightTitle(tabID: UUID, sessionID: UUID) -> String? {
        guard let title = oversightTabTitles[tabID], title.sessionID == sessionID else { return nil }
        return title.name
    }

    func executionSessionTitle(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> String? {
        guard endpoint.workspaceID == key.owner.workspaceID else { return nil }
        if let savedTarget {
            guard savedTarget.entry.id == endpoint.sessionID, savedTarget.tab.id == endpoint.tabID else { return nil }
            return savedTitle ?? savedTarget.entry.name
        }
        return oversightTitle(for: endpoint)
    }

    /// The live title, only while it is still eligible for automatic naming.
    func defaultExecutionSessionTitle(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> String? {
        executionSessionTitle(for: endpoint).flatMap { ComposeTabState.isDefaultName($0) ? $0 : nil }
    }

    private(set) var oversightPrimaryRoot: String?
    private(set) var oversightWorkspaceName: String?
    private var oversightWorkingRevision: UInt64?
    private var oversightClaims: [DomainProtectedAgentIdentity] = []
    private(set) var censusWorkspace: AgentSessionWorkspaceDescriptor?

    /// Accepts committed metadata only. An unsaved edit or a lagging presenter's copy cannot
    /// replace the name used in a newly dispatched Lane update.
    func acceptOversightMetadata(_ snapshot: DomainWorkspaceSnapshot) -> (tabs: Set<UUID>, locationInputsChanged: Bool) {
        let metadata = snapshot.document.metadata
        let revision = snapshot.revisions.workingRevision
        guard metadata.workspaceID == key.owner.workspaceID, snapshot.health != .removed,
              oversightWorkingRevision.map({ $0 < revision }) ?? true else { return ([], false) }
        oversightWorkingRevision = revision
        let oldName = oversightWorkspaceName
        let oldRoot = oversightPrimaryRoot
        oversightWorkspaceName = metadata.name
        oversightPrimaryRoot = metadata.canonicalLoadableRepoPaths.first
        var tabs = Set<UUID>()
        if savedTarget == nil {
            for context in metadata.contexts {
                let tabID = context.identity.contextID
                if let session = hostBinding?.scope?.sessions[tabID],
                   session.activeAgentSessionID != context.activeAgentSessionID { continue }
                let title = OversightTabTitle(
                    sessionID: context.activeAgentSessionID,
                    name: AgentSessionRestoreSupport.normalizedSessionTitle(context.name)
                )
                if oversightTabTitles.updateValue(title, forKey: tabID) != title { tabs.insert(tabID) }
            }
        }
        oversightClaims = metadata.agentIdentityClaims
        censusWorkspace = AgentSessionWorkspaceDescriptor(censusDocument: snapshot.document)
        linkCensus?.acceptTabs(oversightClaims, revision: revision, workspace: censusWorkspace, titlesChanged: !tabs.isEmpty)
        return (tabs, oldName != oversightWorkspaceName || oldRoot != oversightPrimaryRoot)
    }

    var catalogFileLease: AgentHostWorkspaceResources.Lease? {
        guard let workspaceLease, workspaceLease.fileAccess.permitsWorkspaceFiles else { return nil }
        return workspaceLease
    }

    private(set) var isReleased = false
    private(set) weak var lifecycleProjectionOwner: AgentWorkspaceSessionIndexStore?
    private struct HostBinding {
        weak var scope: AgentSessionRuntimeStore.Scope?
        let hostIdentity: ObjectIdentifier
    }

    private var hostBinding: HostBinding?

    init(
        windowID: Int, authority: DomainWorkspaceAuthorityClient,
        activations: AgentWorkspaceSessionIndexStore,
        resources: AgentHostWorkspaceResources, settings: APISettingsRuntimeLease,
        savedTarget: AgentSavedSessionTargetLoader.Target? = nil, retainedChildSessionID: UUID? = nil
    ) throws {
        guard let owner = activations.latestSessionIndexOwner, owner.workspaceID != nil,
              !settings.isReleased, resources.contexts != nil,
              savedTarget.map({ $0.workspace.id == owner.workspaceID }) ?? true
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        key = .init(windowID: windowID, owner: owner)
        self.authority = authority
        self.activations = activations
        self.resources = resources
        self.settings = settings
        self.savedTarget = savedTarget
        self.retainedChildSessionID = retainedChildSessionID
        savedSelection = savedTarget?.tab.selection
    }

    /// A child owns its own activation and settings lease. It borrows the exact parent's file
    /// store and authority, not a presenter or the parent's saved-carrier proof.
    func makeChildActivation(routeID: Int, workspace: WorkspaceModel, childSessionID: UUID) async throws -> AgentSessionHostWorkspaceActivation {
        guard isCurrent, catalogFileLease?.rootsAreCurrent == true,
              workspace.id == key.owner.workspaceID, routeID != authority.windowID,
              let childSettings = APISettingsRuntimeLease.acquire(from: settings.settings)
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let index = AgentWorkspaceSessionIndexStore()
        index.receiveWorkspaceSwitchNotification(workspace)
        let childResources = if let attachment = resources.runtimeAttachment {
            await AgentHostWorkspaceResources.attach(workspaceID: workspace.id, rootPaths: [], registry: attachment.registry, contexts: resources.contexts)
        } else {
            resources
        }
        do {
            guard isCurrent, !Task.isCancelled, childResources.files === resources.files else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            return try .init(
                windowID: routeID,
                authority: .init(store: authority.store, windowID: routeID, metadataPathPolicy: authority.metadataPathPolicy),
                activations: index, resources: childResources, settings: childSettings, retainedChildSessionID: childSessionID
            )
        } catch {
            await childResources.releaseRuntimeAttachment()
            childSettings.release()
            throw error
        }
    }

    /// For saved execution the loader establishes the session-to-carrier relationship. The
    /// canonical document proves placement; the original writer proves execution authority.
    /// Project the saved session ID only into request-local bytes, never into a visible tab.
    func executionTab(in snapshot: DomainWorkspaceSnapshot, command: AgentSessionRuntimeStore.Command) -> ComposeTabState? {
        executionTab(in: snapshot, workspaceID: command.identity.workspaceID, tabID: command.writer.session.tabID, sessionID: command.identity.sessionID)
    }

    func executionTab(in snapshot: DomainWorkspaceSnapshot, workspaceID: UUID, tabID: UUID, sessionID: UUID) -> ComposeTabState? {
        guard snapshot.document.workspaceID == workspaceID, snapshot.health != .removed else { return nil }
        if let savedTarget {
            guard savedTarget.entry.id == sessionID, savedTarget.tab.id == tabID,
                  !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID),
                  let workspace = try? WorkspaceModel.sessionWorkspace(from: snapshot.document),
                  var tab = savedTarget.carrier(in: workspace) else { return nil }
            // A different session may be displayed on this carrier. Its title cannot
            // grant or veto automatic naming for the historical session.
            if tab.activeAgentSessionID != sessionID || tab.hasDefaultName {
                tab.name = savedTitle ?? savedTarget.entry.name
            }
            tab.activeAgentSessionID = sessionID
            if let savedSelection { tab.selection = savedSelection }
            if let savedPrompt { tab.promptText = savedPrompt.text
                if savedPrompt.clearsOverride { tab.contextOverrides.useOverridePrompt = false
                    tab.contextOverrides.overridePromptText = ""
                }
            }
            return tab
        }
        let matches = snapshot.contexts.filter { $0.metadata.identity.contextID == tabID && $0.health != .removed }
        guard matches.count == 1, let carrier = matches.first,
              let tab = try? JSONDecoder().decode(ComposeTabState.self, from: carrier.metadata.documentBytes),
              tab.id == tabID, tab.activeAgentSessionID == sessionID else { return nil }
        return tab
    }

    /// Compare the inputs the run borrows from the workspace. The selected tab, pin
    /// state and unrelated document revisions are independent of this command.
    private func executionInputMatches(
        _ captured: DomainWorkspaceSnapshot, _ current: DomainWorkspaceSnapshot,
        command: AgentSessionRuntimeStore.Command
    ) -> Bool {
        // A saved target's placement comes from the canonical document revision. Matching
        // bytes after removal and reinsertion cannot renew the old carrier receipt.
        if savedTarget != nil { return captured == current }
        let before = captured.document.metadata
        let after = current.document.metadata
        guard captured.document.fileURL == current.document.fileURL,
              before.repoPaths == after.repoPaths, before.customStoragePath == after.customStoragePath,
              before.isSystemWorkspace == after.isSystemWorkspace, before.isEphemeral == after.isEphemeral,
              before.consolidatedIntoWorkspaceID == after.consolidatedIntoWorkspaceID,
              !captured.health.acceptsMutations || current.health.acceptsMutations,
              let original = executionTab(in: captured, command: command),
              let live = executionTab(in: current, command: command)
        else { return false }
        return live.selection == original.selection && live.promptText == original.promptText
    }

    func validateExecutionInput(
        lease: AgentHostWorkspaceResources.Lease, command: AgentSessionRuntimeStore.Command
    ) async -> Bool {
        // The lease's execution lineage survives pinning and focus changes but rejects an
        // execution-relevant edit even when the old bytes were subsequently restored.
        guard isCurrent, command.isCurrent, await lease.isCurrent(requiresExactSnapshot: savedTarget != nil)
        else { return false }
        return isCurrent && command.isCurrent && lease.rootsAreCurrent && !Task.isCancelled
    }

    /// Only pre-installation and presenter attachment follow the window's latest epoch. Once
    /// bound, this exact host keeps its resources across unrelated presentation changes. Losing
    /// that binding never falls back to a newly selected presenter or host.
    var isCurrent: Bool {
        guard !isReleased, !settings.isReleased else { return false }
        guard let binding = hostBinding else { return activations.latestSessionIndexOwner == key.owner }
        guard let scope = binding.scope, !scope.hasReleasedWriterClaims,
              let host = scope.executableHost, ObjectIdentifier(host) == binding.hostIdentity,
              host.workspaceActivation === self, host.routeID == authority.windowID, !host.route.isClosing
        else { return false }
        return true
    }

    var isPresenterCurrent: Bool {
        isCurrent && activations.latestSessionIndexOwner == key.owner
    }

    /// Called once by composition while the original presenter epoch is still current, before
    /// any session is visible. This is resource ownership, not writer or provider admission.
    func bind(to host: AgentSessionRuntimeHost) throws {
        guard hostBinding == nil, isPresenterCurrent, host.workspaceActivation === self,
              host.scope.executableHost === host, host.scope.sessions.isEmpty,
              !host.scope.isRetiring, !host.scope.hasReleasedWriterClaims,
              host.routeID == authority.windowID, !host.route.isClosing
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        hostBinding = HostBinding(scope: host.scope, hostIdentity: ObjectIdentifier(host))
    }

    /// Assign local projection repair to the last qualified presenter. A passive mirror may
    /// observe this writer, but cannot use it to republish that mirror's old carrier fields.
    func recordLifecycleProjectionOwner(
        _ presenter: AgentWorkspaceSessionIndexStore, owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
    ) {
        guard isCurrent, savedTarget == nil, owner.workspaceID == key.owner.workspaceID,
              presenter.isOwnerCurrent(owner) else { return }
        lifecycleProjectionOwner = presenter
    }

    func owns(scope: AgentSessionRuntimeStore.Scope, route: MCPHostRouteResources) -> Bool {
        guard isCurrent, hostBinding?.scope === scope,
              let host = scope.executableHost, host.route === route else { return false }
        return true
    }

    /// The workspace lease authorizes chat and saved state. File-capable invocations
    /// separately require a retained project catalog.
    func prepareVisibleWorkspace(
        fileSystemSettings: FileSystemSettingsSnapshot
    ) async throws -> AgentHostWorkspaceResources.Lease {
        guard savedTarget == nil, isPresenterCurrent, workspaceLease == nil,
              let workspaceID = key.owner.workspaceID,
              let original = await authority.canonicalWorkspaceSnapshot(workspaceID), original.health != .removed,
              isPresenterCurrent
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        let lease = try await resources.prepareVisibleWorkspace(original, fileSystemSettings: fileSystemSettings) {
            self.isPresenterCurrent
        }
        return try await installWorkspaceLease(lease) { self.isPresenterCurrent }
    }

    /// Saved and child hosts can retain only complete project resources. The saved
    /// activator additionally proves its historical carrier against canonical bytes.
    @discardableResult
    func retainHostFileResources(rootIDs: [UUID]) async throws -> AgentHostWorkspaceResources.Lease {
        guard let workspaceID = key.owner.workspaceID, isCurrent, workspaceLease == nil else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let lease = try await resources.acquire(
            workspaceID: workspaceID, rootIDs: rootIDs, authority: .canonical, admits: admitsWorkspace
        )
        return try await installWorkspaceLease(lease) { self.isCurrent }
    }

    private func admitsWorkspace(_ snapshot: DomainWorkspaceSnapshot) -> Bool {
        guard let savedTarget else { return true }
        guard let workspace = try? WorkspaceModel.sessionWorkspace(from: snapshot.document) else { return false }
        return savedTarget.carrier(in: workspace) != nil
    }

    private func installWorkspaceLease(
        _ lease: AgentHostWorkspaceResources.Lease, isCurrent: () -> Bool
    ) async throws -> AgentHostWorkspaceResources.Lease {
        let workspaceID = lease.snapshot.document.workspaceID
        guard let current = await authority.canonicalWorkspaceSnapshot(workspaceID),
              current.health != .removed,
              current.isInSameExecutionLineage(as: lease.snapshot),
              admitsWorkspace(current), isCurrent(), lease.rootsAreCurrent, !Task.isCancelled, workspaceLease == nil
        else {
            await lease.release()
            throw AgentHostWorkspaceResources.Failure.contextChanged
        }
        _ = acceptOversightMetadata(current)
        workspaceLease = lease
        return lease
    }

    /// An advertised alias stays usable for the bound host after a window detaches its root.
    /// Only the first successful publication for an exact lifetime transfers its receipt.
    func adoptAdvertisedGitRoot(id: UUID, retention: WorkspaceFileContextStore.RootRetention) -> Bool {
        guard isCurrent, advertisedGitRootRetentions[id] == nil else { return false }
        advertisedGitRootRetentions[id] = retention
        return true
    }

    func commitHostSelection(
        _ selection: StoredSelection, replacing previous: StoredSelection,
        in snapshot: DomainWorkspaceSnapshot, command: AgentSessionRuntimeStore.Command,
        connectionID: UUID, validatesOrigin: @escaping @MainActor @Sendable () async -> Bool
    ) async throws -> DomainWorkspaceSnapshot? {
        try await commitHostContext(selection: selection, previous: previous, in: snapshot, command: command, connectionID: connectionID, validatesOrigin: validatesOrigin)
    }

    func commitHostContext(
        selection: StoredSelection, previous: StoredSelection, prompt: String? = nil, clearsPromptOverride: Bool = false, expectedSavedRevision: UInt64? = nil,
        in snapshot: DomainWorkspaceSnapshot, command: AgentSessionRuntimeStore.Command, connectionID: UUID,
        validatesOrigin: @escaping @MainActor @Sendable () async -> Bool
    ) async throws -> DomainWorkspaceSnapshot? {
        guard await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID) == snapshot,
              await validatesOrigin() else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        try command.requireCurrent()
        guard !Task.isCancelled, isCurrent, hostBinding?.scope === command.writer.scope,
              let original = executionTab(in: snapshot, command: command), original.selection == previous,
              expectedSavedRevision.map({ $0 == savedContextRevision }) ?? true
        else { throw AgentHostWorkspaceResources.Failure.contextChanged }
        let title = original.hasDefaultName && prompt != original.promptText ? prompt.flatMap(ComposeTabState.taskTitle(from:)) : nil
        guard selection != previous || prompt.map({ $0 != original.promptText || (clearsPromptOverride && original.contextOverrides.useOverridePrompt) }) == true else { return nil }
        if savedTarget != nil {
            // Historical execution cannot publish a selection into a different displayed chat.
            if let title { savedTitle = title }
            savedSelection = selection
            if let prompt { savedPrompt = (prompt, clearsPromptOverride || savedPrompt?.clearsOverride == true) }
            savedContextRevision &+= 1
            return nil
        }
        let tabID = command.writer.session.tabID
        guard let context = snapshot.contexts.first(where: { $0.metadata.identity.contextID == tabID }),
              var workspace = try? WorkspaceModel.sessionWorkspace(from: snapshot.document),
              !workspace.composeTabsDecodeWasLossy,
              let index = workspace.composeTabs.firstIndex(where: { $0.id == tabID && $0.activeAgentSessionID == command.identity.sessionID })
        else { throw AgentHostWorkspaceResources.Failure.contextChanged }
        let previousTab = workspace.composeTabs[index]
        if let title { workspace.composeTabs[index].name = title }
        workspace.composeTabs[index].selection = selection
        if let prompt {
            workspace.composeTabs[index].promptText = prompt
            if clearsPromptOverride {
                workspace.composeTabs[index].contextOverrides.useOverridePrompt = false
                workspace.composeTabs[index].contextOverrides.overridePromptText = ""
            }
        }
        let document = try DomainWorkspaceDocument.decode(documentBytes: JSONEncoder().encode(workspace), fileURL: snapshot.document.fileURL)
        // Register before the write: the window can observe the publication before this resumes.
        let commit = AgentSessionLifecycleAuthority.HostContextCommit(
            previousTab: previousTab, committedTab: workspace.composeTabs[index]
        )
        guard hostContextWritesByTabID[tabID, default: .init()].begin(commit) else {
            throw AgentHostWorkspaceResources.Failure.contextChanged
        }
        let outcome = await authority.store.replaceWorkingContext(
            document: document, workspaceRevision: snapshot.revisions.workingRevision, contextRevision: context.revisions.workingRevision,
            connectionID: connectionID, validatesOrigin: validatesOrigin
        )
        // Report the actual commit receipt. A rebind after durable IO cannot roll it back.
        guard outcome.errorCode == nil, let after = outcome.workspace,
              after.document.contentDigest == document.contentDigest
        else {
            hostContextWritesByTabID[tabID]?.finish(commit.id, succeeded: false)
            if hostContextWritesByTabID[tabID]?.isEmpty == true { hostContextWritesByTabID[tabID] = nil }
            throw AgentHostWorkspaceResources.Failure.contextChanged
        }
        hostContextWritesByTabID[tabID]?.finish(commit.id, succeeded: true)
        return after
    }

    func hostContextWrites(for tabID: UUID) -> AgentSessionLifecycleAuthority.HostContextWrites? {
        hostContextWritesByTabID[tabID]
    }

    func settleHostContextCommits(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for tabID in hostContextWritesByTabID.keys {
            hostContextWritesByTabID[tabID]?.settle(ids)
            if hostContextWritesByTabID[tabID]?.isEmpty == true { hostContextWritesByTabID[tabID] = nil }
        }
    }

    enum HostTabNameCommitResult: Equatable {
        case unchanged
        case applied(snapshot: DomainWorkspaceSnapshot?, name: String)
    }

    /// Automatic session naming via `set_status` applies only while the target tab still carries
    /// a default placeholder title, never overwriting manual or already-assigned names.
    func commitHostTabNameIfDefault(
        _ name: String,
        command: AgentSessionRuntimeStore.Command,
        connectionID: UUID,
        validatesOrigin: @escaping @MainActor @Sendable () async -> Bool
    ) async throws -> HostTabNameCommitResult {
        for _ in 0 ..< 4 {
            guard let snapshot = await authority.canonicalWorkspaceSnapshot(command.identity.workspaceID),
                  await validatesOrigin()
            else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            try command.requireCurrent()
            guard !Task.isCancelled, isCurrent, hostBinding?.scope === command.writer.scope,
                  snapshot.health != .removed,
                  let original = executionTab(in: snapshot, command: command)
            else {
                throw AgentHostWorkspaceResources.Failure.contextChanged
            }
            guard original.hasDefaultName, original.name != name else {
                return .unchanged
            }
            if savedTarget != nil {
                savedTitle = name
                return .applied(snapshot: nil, name: name)
            }
            let tabID = command.writer.session.tabID
            guard let context = snapshot.contexts.first(where: { $0.metadata.identity.contextID == tabID }),
                  var workspace = try? JSONDecoder().decode(WorkspaceModel.self, from: snapshot.document.documentBytes),
                  !workspace.composeTabsDecodeWasLossy,
                  workspace.composeTabs.count(where: { $0.id == tabID }) == 1,
                  !workspace.stashedTabs.contains(where: { $0.tab.id == tabID }),
                  let index = workspace.composeTabs.firstIndex(where: { $0.id == tabID && $0.activeAgentSessionID == command.identity.sessionID })
            else {
                throw AgentHostWorkspaceResources.Failure.contextChanged
            }
            guard workspace.composeTabs[index].hasDefaultName, workspace.composeTabs[index].name != name else {
                return .unchanged
            }
            workspace.composeTabs[index].name = name
            workspace.composeTabs[index].lastModified = Date()
            let document = try DomainWorkspaceDocument.decode(
                documentBytes: JSONEncoder().encode(workspace),
                fileURL: snapshot.document.fileURL
            )
            let outcome = await authority.store.replaceWorkingContext(
                document: document,
                workspaceRevision: snapshot.revisions.workingRevision,
                contextRevision: context.revisions.workingRevision,
                connectionID: connectionID,
                validatesOrigin: validatesOrigin
            )
            if outcome.errorCode == nil, let after = outcome.workspace,
               after.document.contentDigest == document.contentDigest
            {
                return .applied(snapshot: after, name: name)
            }
            if outcome.errorCode == .stateConflict {
                continue
            }
            throw AgentHostWorkspaceResources.Failure.contextChanged
        }
        throw AgentHostWorkspaceResources.Failure.contextChanged
    }

    var modelAvailability: AgentModelCatalog.AvailabilityContext? {
        providerSettings?.agentModeAvailabilityContext
    }

    var providerSettings: APISettingsViewModel? {
        isCurrent ? settings.settings : nil
    }

    #if DEBUG
        func test_hasSettingsLease(from owner: APISettingsViewModel) -> Bool {
            !settings.isReleased && settings.settings === owner
        }
    #endif

    func capture(
        command: AgentSessionRuntimeStore.Command, route: MCPHostRouteResources
    ) async throws -> AgentSessionHostStartupResources {
        try command.requireCurrent()
        guard case .restored = command.requirement, isCurrent, command.identity.workspaceID == key.owner.workspaceID,
              !route.isClosing, authority.windowID == route.identity.routeID
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let lease = try await captureLease(command: command, route: route)
        do {
            let captured = try AgentSessionHostStartupResources(
                origin: command, lease: lease, settings: settings, activations: activations,
                route: route, hostActivation: self
            )
            guard captured.carrierSessionID == command.identity.sessionID else {
                throw AgentHostWorkspaceResources.Failure.contextUnavailable
            }
            return captured
        } catch {
            await lease.release()
            throw error
        }
    }

    /// Input capture is not provider-start admission. Initial worktree recovery may hold the
    /// original creation command while a transition is in progress; it must not fabricate a
    /// restored command or replace its captured document when validating rendered input.
    func captureInput(
        command: AgentSessionRuntimeStore.Command, route: MCPHostRouteResources
    ) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput {
        let lease = try await captureLease(command: command, route: route)
        let session = command.writer.session
        guard let tab = executionTab(in: lease.snapshot, command: command)
        else {
            throw AgentHostWorkspaceResources.Failure.contextUnavailable
        }
        let bindings = session.worktreeBindings
        _ = try lease.executionDirectory(for: bindings)
        let current: @MainActor () -> Bool = {
            !Task.isCancelled && command.isCurrent && self.isCurrent && !route.isClosing
                && lease.rootsAreCurrent && session.worktreeBindings == bindings
        }
        guard current() else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        return .init(workspace: .init(
            store: resources.files,
            lookupSource: .init(activeAgentSessionID: command.identity.sessionID, worktreeBindings: bindings),
            workspacePaths: lease.projectPaths,
            retainedRoots: lease, validation: .captured(isCurrent: current, validate: {
                guard current(), await self.validateExecutionInput(lease: lease, command: command) else { return false }
                return current()
            })
        ), selection: tab.selection, promptText: tab.promptText)
    }

    func captureWorktreeAdmission(
        command: AgentSessionRuntimeStore.Command, route: MCPHostRouteResources
    ) async throws -> AgentSessionWorktreeRuntime.Admission {
        try command.requireCurrent()
        guard owns(scope: command.writer.scope, route: route), !route.isClosing else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        guard let base = catalogFileLease else { throw AgentHostWorkspaceResources.Failure.workspaceFilesUnavailable }
        let workspaceID = command.identity.workspaceID
        let bindings = command.writer.session.worktreeBindings
        // Worktree discovery and binding use the repository roots, carrier and original
        // bindings. Compose content changes have no bearing on that placement.
        let current: @MainActor () -> Bool = {
            self.owns(scope: command.writer.scope, route: route) && !route.isClosing && base.rootsAreCurrent
        }
        let readPlacement: @MainActor () async throws -> DomainWorkspaceSnapshot? = {
            try Task.checkCancellation()
            try command.requireCurrent()
            guard current(), await base.retainedRootsAreCurrent(), current(),
                  let snapshot = await self.authority.canonicalWorkspaceSnapshot(workspaceID)
            else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
            let metadata = snapshot.document.metadata
            guard current(), snapshot.document.fileURL == base.snapshot.document.fileURL, !metadata.isSystemWorkspace,
                  metadata.canonicalLoadableRepoPathSet == base.snapshot.document.metadata.canonicalLoadableRepoPathSet,
                  self.executionTab(in: snapshot, command: command) != nil
            else { return nil }
            try command.requireCurrent()
            return snapshot
        }
        guard let initial = try await readPlacement() else { throw AgentHostWorkspaceResources.Failure.contextUnavailable }
        let metadata = initial.document.metadata
        let repoPaths = metadata.canonicalLoadableRepoPaths
        let validatePlacement: @MainActor () async throws -> Void = {
            guard let latest = try await readPlacement(),
                  latest.document.metadata.canonicalLoadableRepoPaths == repoPaths,
                  latest.document.metadata.customStoragePath == metadata.customStoragePath
            else { throw AgentSessionWorktreeRuntime.TransitionError.stale }
        }
        let admission = AgentSessionWorktreeRuntime.Admission(command: command, resources: .init(
            store: resources.files, fallbackWorkspacePath: repoPaths.first,
            declaredRepoPaths: repoPaths, storageDirectory: metadata.customStoragePath,
            retainedRoots: base, awaitRootReadiness: validatePlacement, validatePlacement: validatePlacement, isCurrent: current
        ), bindings: bindings)
        try admission.requireCurrent()
        return admission
    }

    private func captureLease(
        command: AgentSessionRuntimeStore.Command, route: MCPHostRouteResources
    ) async throws -> AgentHostWorkspaceResources.Lease {
        try command.requireCurrent()
        guard owns(scope: command.writer.scope, route: route), command.identity.workspaceID == key.owner.workspaceID,
              !route.isClosing, authority.windowID == route.identity.routeID, let base = workspaceLease
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let workspaceID = command.identity.workspaceID
        let admits: (DomainWorkspaceSnapshot) -> Bool = { self.executionTab(in: $0, command: command) != nil }
        let matchesSnapshot: (DomainWorkspaceSnapshot, DomainWorkspaceSnapshot) -> Bool = {
            self.executionInputMatches($0, $1, command: command)
        }
        let lease = try await base.capture(
            workspaceID: workspaceID, authority: .canonical, matchesSnapshot: matchesSnapshot, admits: admits
        )
        do {
            try await WorkspaceOpeningAvailability.requireAvailable(lease.snapshot)
            guard await lease.isCurrent() else { throw AgentHostWorkspaceResources.Failure.contextChanged }
            if savedTarget != nil {
                guard let canonical = await authority.canonicalWorkspaceSnapshot(workspaceID),
                      executionInputMatches(lease.snapshot, canonical, command: command), lease.rootsAreCurrent
                else {
                    throw AgentHostWorkspaceResources.Failure.contextChanged
                }
            }
            try Task.checkCancellation()
            try command.requireCurrent()
            guard isCurrent, lease.rootsAreCurrent, !route.isClosing else {
                throw AgentHostWorkspaceResources.Failure.authorityUnavailable
            }
            return lease
        } catch {
            await lease.release()
            throw error
        }
    }

    /// Only the host's acknowledged drain calls this; neither presentation detach nor a failed
    /// request releases resources still captured by another originating request.
    func release() async {
        guard !isReleased else { return }
        isReleased = true
        let lease = workspaceLease
        let gitRetentions = advertisedGitRootRetentions
        workspaceLease = nil
        advertisedGitRootRetentions.removeAll()
        await lease?.release()
        for retention in gitRetentions.values {
            await resources.files.releaseRootRetention(retention)
        }
        if resources.runtimeAttachment != nil {
            await resources.releaseRuntimeAttachment()
        } else if savedTarget != nil {
            // Saved composition created this private store, including roots loaded before a failed lease acquisition.
            let rootIDs = await resources.files.rootRefs().map(\.id)
            await resources.files.unloadRoots(ids: rootIDs)
        }
        settings.release()
    }
}

private extension AgentSessionWorkspaceDescriptor {
    /// Use the authority's validated metadata, never a view's possibly unsaved workspace.
    init?(censusDocument document: DomainWorkspaceDocument) {
        let metadata = document.metadata
        guard metadata.workspaceID == document.workspaceID else { return nil }
        self.init(
            id: document.workspaceID, name: metadata.name, isEphemeral: metadata.isEphemeral,
            customStoragePath: metadata.customStoragePath, registeredDocumentURL: document.fileURL.standardizedFileURL,
            registeredStorageRoot: WorkspaceModel.registeredStorageRoot(for: document.fileURL, customStoragePath: metadata.customStoragePath)
        )
    }
}

/// Connect the workspace census to the retained hosts and their live index publishers.
@MainActor
final class AgentSessionLinkCensusObservation {
    private weak var runtime: AgentSessionRuntimeStore?
    private var store: AgentSessionLinkCensusStore
    private var bindings: AgentRuntimeSubscription?
    private var subscriptions: [AnyCancellable] = []
    let changed = PassthroughSubject<Set<UUID>, Never>()

    init(workspaceID: UUID, runtime: AgentSessionRuntimeStore) {
        store = AgentSessionLinkCensusStore(workspaceID: workspaceID)
        self.runtime = runtime
        bindings = runtime.observeWriterRunStateChanges { [weak self] ids in
            self?.writersChanged(ids)
        }
    }

    func snapshot(for workspace: AgentSessionWorkspaceDescriptor?) -> AgentSessionLinkSubagentCensus? {
        store.snapshot(for: workspace)
    }

    private func writersChanged(_ ids: Set<UUID>) {
        guard let runtime else { return }
        let workspaceID = store.workspaceID
        guard let parents = store.updateWriters(ids, current: {
            runtime.censusWriter(workspaceID: workspaceID, sessionID: $0)
        }) else {
            rebuild(reconcile: true)
            return
        }
        if !parents.isEmpty { changed.send(parents) }
    }

    func acceptTabs(
        _ claims: [DomainProtectedAgentIdentity], revision: UInt64, workspace: AgentSessionWorkspaceDescriptor?,
        titlesChanged: Bool = false, attaching: Bool = false
    ) {
        switch store.acceptTabs(claims, revision: revision, workspace: workspace, titlesChanged: titlesChanged, attaching: attaching) {
        case .unchanged: break
        case .rebuild: rebuild()
        case .reconnect: rebuild(reconcile: true)
        }
    }

    func prime(from activation: AgentSessionHostWorkspaceActivation) {
        guard let generation = store.primeGeneration else { return }
        Task { [weak self, weak activation] in
            guard let self, let activation, generation == store.primeGeneration else { return }
            await refresh(from: activation)
        }
    }

    func refresh(from activation: AgentSessionHostWorkspaceActivation) async {
        guard activation.isCurrent, activation.workspaceLease != nil,
              let request = store.beginRefresh(for: activation.censusWorkspace) else { return }
        let rows = try? await AgentSessionDataService.shared.linkCensusMetadata(for: request.workspace)
        guard !Task.isCancelled, activation.isCurrent, activation.workspaceLease != nil,
              activation.censusWorkspace == request.workspace, store.finishRefresh(request, rows: rows) else { return }
        rebuild()
    }

    func rebuild(reconcile: Bool = false) {
        guard let runtime else { return }
        var index = AgentSessionLinkCensusStore.Index()
        var sessions: [AgentSessionLinkSubagentCensus.LiveInput] = []
        if reconcile || store.workspace == nil { subscriptions.removeAll() }
        if let workspace = store.workspace {
            sessions = runtime.censusSessions(workspaceID: workspace.id)
            for host in runtime.retainedExecutionHosts {
                guard let activation = host.workspaceActivation, activation.censusWorkspace == workspace, activation.isCurrent else { continue }
                let source = activation.activations
                let snapshot = source.censusIndex(for: workspace)
                index.merge(entries: snapshot.entries, ready: snapshot.ready)
                for session in host.scope.sessions.values {
                    guard let id = session.activeAgentSessionID else { continue }
                    index.titles[id] = activation.oversightTitle(tabID: session.tabID, sessionID: id)
                }
                if reconcile {
                    source.censusIndexChanges
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] in
                            MainActor.assumeIsolated { self?.rebuild() }
                        }
                        .store(in: &subscriptions)
                }
            }
        }
        let parents = store.rebuild(index: index, sessions: sessions, isDeleted: { runtime.deletionStatus($0) == .deleted })
        if let parents { changed.send(parents) }
    }
}

/// Asks for a task title only while the live tab has a default one and the run offers `set_status`.
@MainActor
enum AgentSessionLinkTabNaming {
    /// Samples the live title and returned tool list. A missing catalog skips the cue.
    static func cue(
        for session: AgentTabSession, dispatchID: AgentSessionLinkPromptDispatchID, links: AgentSessionLinkExecutionRuntime
    ) -> String? {
        guard links.commands.isAvailable(), !dispatchID.isWaitingContinuation,
              !AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(session, dispatchID),
              links.sessions[session.tabID] === session,
              let endpoint = links.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let title = links.scope?.executableHost?.workspaceActivation?.defaultExecutionSessionTitle(for: endpoint),
              ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.setStatus),
              let projection = links.agentSessionLinkRunCatalogProjectionByEndpoint[endpoint],
              let route = projection.routeToken, route.runID == session.runID, route.observerEndpoint == endpoint,
              projection.returnedCatalog?[MCPWindowToolName.setStatus]?.count == 1,
              links.hasCurrentRunCatalogRouteTokenInCurrentMCPServer(route, tabID: session.tabID)
        else { return nil }
        return AgentSessionLinkPromptComposer.tabNamingCue(forDefaultTitle: title)
    }

    /// Rebuilds a retry from its released claim and a fresh title sample.
    static func retryText(
        _ text: String, claim: AgentSessionLinkOutboundPromptClaim?, session: AgentTabSession,
        dispatchID: AgentSessionLinkPromptDispatchID, links: AgentSessionLinkExecutionRuntime?
    ) -> String {
        let namingCue = links.flatMap { cue(for: session, dispatchID: dispatchID, links: $0) }
        return AgentSessionLinkPromptComposer.decorated(text, tabNamingCue: namingCue, fragment: claim?.fragment)
    }
}
