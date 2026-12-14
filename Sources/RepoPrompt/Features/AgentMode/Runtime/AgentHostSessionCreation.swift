import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// One writer owns carrier publication, the configured first save and compensation.
/// The same transaction provisions tool-owned children and ordinary managed lanes.
@MainActor
final class AgentHostSessionCreation {
    enum Kind {
        case child(parentID: UUID)
        case oversightLane(creatorID: UUID)

        var usesDedicatedHost: Bool {
            if case .child = self { return true }
            return false
        }

        @MainActor
        func setProvenance(on session: AgentTabSession, bindingExistingTab: Bool) {
            switch self {
            case let .child(parentID):
                session.parentSessionID = parentID
                // Running into a user-supplied tab establishes lineage, not cleanup ownership.
                if !bindingExistingTab { session.ownedSubagentOf = parentID }
            case let .oversightLane(creatorID): session.createdByOverseerSessionID = creatorID
            }
        }
    }

    @MainActor
    struct PublicationFailure: Error {
        let result: WorkspaceAgentFreshAdmission.Result
    }

    private final class PendingWriter {
        var command: AgentSessionRuntimeStore.Command?
        var stopFence: AgentRunStartStopFence?
    }

    let host: AgentSessionRuntimeHost
    let command: AgentSessionRuntimeStore.Command
    let creation: AgentSessionCreationHandle
    let stopFence: AgentRunStartStopFence
    private let publication: WorkspaceAgentCanonicalFreshAdmission
    private let claim: AgentProvisionalAdmissionClaim
    private let cleanupUnpublishedWriter: @MainActor (AgentSessionRuntimeStore.Writer?) async -> Void
    private var attemptedConfiguredSave = false
    private var configuredSaveWaiters: [CheckedContinuation<Void, Never>]?

    private init(
        host: AgentSessionRuntimeHost, command: AgentSessionRuntimeStore.Command, creation: AgentSessionCreationHandle,
        stopFence: AgentRunStartStopFence, publication: WorkspaceAgentCanonicalFreshAdmission, claim: AgentProvisionalAdmissionClaim,
        cleanupUnpublishedWriter: @escaping @MainActor (AgentSessionRuntimeStore.Writer?) async -> Void
    ) {
        self.host = host
        self.command = command
        self.creation = creation
        self.stopFence = stopFence
        self.publication = publication
        self.claim = claim
        self.cleanupUnpublishedWriter = cleanupUnpublishedWriter
    }

    static func publish(
        on host: AgentSessionRuntimeHost, allocation: AgentSessionCreationClaim, kind: Kind, name: String?,
        bindingEmptyTabID: UUID? = nil, connectionID: UUID?, validateSource: @escaping @MainActor () async -> Bool,
        sourceIsCurrent: @escaping @MainActor () -> Bool, provesSource: @escaping @MainActor (DomainWorkspaceSnapshot) -> Bool,
        didPublishTab: @MainActor (ComposeTabState) -> Void = { _ in }
    ) async throws -> AgentHostSessionCreation {
        guard let activation = host.workspaceActivation else {
            if kind.usesDedicatedHost { host.beginRetirement().startIfNeeded() }
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let workspaceID = allocation.workspaceID
        let pending = PendingWriter()
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedName: String? = if let trimmedName, !trimmedName.isEmpty {
            AgentSession.validatedName(trimmedName)
        } else {
            nil
        }
        let publisher = WorkspaceAgentCanonicalFreshAdmission(
            authority: activation.authority, connectionID: connectionID,
            bindingEmptyTabID: bindingEmptyTabID, bindingEmptyTabName: validatedName
        )
        let cleanup: @MainActor (AgentSessionRuntimeStore.Writer?) async -> Void = { writer in
            await removeUnpublishedWriter(writer, host: host, retireHost: kind.usesDedicatedHost)
        }
        let onRecovery: @MainActor (AgentAdmissionRecoveryOutcome) async -> Void = { outcome in
            switch outcome {
            case .recovered, .alreadyRecovered, .localOnly, .ownershipChanged:
                await cleanup(pending.command?.writer)
            default: break
            }
        }
        do {
            let result = try await publisher.publish(workspaceID: workspaceID, sessionID: allocation.sessionID, adapters: .init(
                makeTab: { workspace in
                    ComposeTabState(
                        name: validatedName ?? ComposeTabState.nextDefaultName(in: workspace.composeTabs), activeAgentSessionID: allocation.sessionID
                    )
                }, prepareWriter: { tab in
                    let scope = host.scope
                    guard scope.sessions[tab.id] == nil, !kind.usesDedicatedHost || scope.sessions.isEmpty,
                          activation.owns(scope: scope, route: host.route), !scope.isRetiring
                    else { return false }
                    let session = scope.makeSession(tabID: tab.id)
                    guard scope.permitsBinding(allocation.sessionID, on: session) else { return false }
                    session.beginPersistentBindingTransition()
                    session.installPersistentSessionBinding(.init(tabID: tab.id, sessionID: allocation.sessionID, workspaceID: workspaceID))
                    guard let creation = session.acceptFreshCreation(allocation, workspaceID: workspaceID) else { return false }
                    kind.setProvenance(on: session, bindingExistingTab: bindingEmptyTabID != nil)
                    pending.stopFence = AgentRunStartStopFence(session: session)
                    var sessions = scope.sessions
                    sessions[tab.id] = session
                    scope.replaceSessions(sessions)
                    guard let command = try? scope.admit(session: session, expectedWorkspaceID: workspaceID, requirement: .creation(creation)) else {
                        sessions.removeValue(forKey: tab.id)
                        scope.replaceSessions(sessions)
                        return false
                    }
                    pending.command = command
                    return true
                }, ownsWriter: { pending.command?.writer.ownsPersistentClaim == true },
                validateSource: validateSource, sourceIsCurrent: sourceIsCurrent, provesSourceInSnapshot: provesSource,
                retainedRecoveryDidSettle: onRecovery
            ))
            guard case let .created(carrier, _, claim) = result, let command = pending.command,
                  let creation = allocation.creationHandle, let stopFence = pending.stopFence
            else { throw PublicationFailure(result: result) }
            didPublishTab(carrier)
            return .init(
                host: host, command: command, creation: creation, stopFence: stopFence,
                publication: publisher, claim: claim, cleanupUnpublishedWriter: cleanup
            )
        } catch {
            if !publisher.hasRetainedRecovery {
                await cleanup(pending.command?.writer)
            }
            throw error
        }
    }

    func requireProvisionalPlacement() throws {
        try command.requireCurrent()
        guard claim.state == .provisional, stopFence.permitsStart(of: command.writer.session), !Task.isCancelled else {
            throw MCPFileToolAuthorityFailure.superseded
        }
    }

    /// Managed lanes keep a durably published identity if configuration fails. A blocked
    /// creation stays unadmittable and requires an explicit user action to become usable.
    func retainIncompleteLane(message: String) {
        command.writer.session.failCreationPreparation(creation, message: message)
        publication.retainPublishedPlacement(claim)
    }

    /// After durable acknowledgement recovery may not remove the carrier. A Stop or lost
    /// caller after acknowledgement prevents launch and leaves the first save intact.
    func commitConfiguredCreation() async throws -> AgentSessionRuntimeStore.Command {
        guard await carrierIsCurrent(command) else { throw MCPFileToolAuthorityFailure.superseded }
        try requireProvisionalPlacement()
        let writer = command.writer
        guard !attemptedConfiguredSave else { throw MCPFileToolAuthorityFailure.superseded }
        attemptedConfiguredSave = true
        configuredSaveWaiters = []
        defer {
            let waiters = configuredSaveWaiters ?? []
            configuredSaveWaiters = nil
            for waiter in waiters {
                waiter.resume()
            }
        }
        guard case .durablySaved = await host.scope.persistence.commitConfiguredCreation(creation, writer: writer),
              publication.acceptConfiguredCreation(claim, writer: writer)
        else { throw MCPFileToolAuthorityFailure.superseded }
        let configured = try writer.admitCommand().get()
        guard await carrierIsCurrent(configured) else { throw MCPFileToolAuthorityFailure.superseded }
        return configured
    }

    private func carrierIsCurrent(_ command: AgentSessionRuntimeStore.Command) async -> Bool {
        guard command.isCurrent, let activation = host.workspaceActivation,
              let snapshot = await activation.authority.canonicalWorkspaceSnapshot(command.identity.workspaceID)
        else { return false }
        return command.isCurrent && activation.owns(scope: host.scope, route: host.route)
            && snapshot.health.acceptsMutations && activation.executionTab(in: snapshot, command: command) != nil
    }

    func discardIfProvisional() async {
        // The workspace rollback must never race the sidecar's acknowledgement. Keep the
        // save in its original caller task so cancellation admission is not changed.
        if configuredSaveWaiters != nil {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                guard configuredSaveWaiters != nil else { waiter.resume()
                    return
                }
                configuredSaveWaiters?.append(waiter)
            }
        }
        guard claim.state == .provisional else { return }
        let writer = command.writer
        // A durable acknowledgement can precede requester cancellation. Never compensate that
        // successful save even when the command no longer has authority to start a provider.
        guard writer.session.qualifiedRestorationReadiness != .authoritative(writer.restoration, .freshBindingDurablyCreated) else { return }
        let cleanup = cleanupUnpublishedWriter
        let outcome = await publication.discard(claim, ownsWriter: { writer.ownsPersistentClaim }, retainedRecoveryDidSettle: { outcome in
            switch outcome {
            case .recovered, .alreadyRecovered, .localOnly, .ownershipChanged:
                await cleanup(writer)
            default: break
            }
        })
        switch outcome {
        case .recovered, .alreadyRecovered, .localOnly, .ownershipChanged:
            await cleanup(writer)
        default: break
        }
    }

    private static func removeUnpublishedWriter(
        _ writer: AgentSessionRuntimeStore.Writer?, host: AgentSessionRuntimeHost, retireHost: Bool
    ) async {
        if let writer, writer.ownsPersistentClaim {
            let scope = host.scope
            let session = writer.session
            guard !session.runState.isActive, session.agentTask == nil,
                  session.qualifiedRestorationReadiness != .authoritative(writer.restoration, .freshBindingDurablyCreated)
            else { return }
            if let context = session.mcpControlContext, let interactions = scope.installedInteractions {
                _ = await scope.mcp.deactivateControlContext(
                    session: session, expectedContext: context, approvalStore: interactions.approvalStore, cleanupRegistration: true
                )
            }
            guard writer.ownsPersistentClaim, session.mcpControlContext == nil, !session.runState.isActive,
                  scope.sessions[session.tabID] === session, !scope.saveQueue.inFlightSessionIDs.contains(writer.identity.sessionID)
            else { return }
            if retireHost {
                guard scope.saveQueue.inFlightSessionIDs.isEmpty, scope.worktrees.pendingTransitions == 0,
                      !scope.continuation.hasPendingStarts, scope.installedInteractions?.hasPendingEffects != true else { return }
            }
            var sessions = scope.sessions
            sessions.removeValue(forKey: session.tabID)
            scope.replaceSessions(sessions)
        }
        if retireHost, host.scope.sessions.isEmpty { host.beginRetirement().startIfNeeded() }
    }
}
