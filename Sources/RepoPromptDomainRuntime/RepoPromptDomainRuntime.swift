import Foundation
import os
import RepoPromptShared

package enum DomainRuntimeMode: String, CaseIterable, Sendable {
    case app
    case standalone
}

package struct DomainRuntimeConfiguration: Sendable {
    package let metadataPathPolicy: AppMetadataPathPolicy?
    package let mode: DomainRuntimeMode
    package let profileIdentifier: String
    package let storageDirectory: URL
    package let workspaceStorageDirectory: URL
    package let eventDirectory: URL
    package let temporaryDirectory: URL
    package let legacyRuntimeDefaults: [String: Data]
    package let externalReloadInterval: Duration?
    package let externalReloadMaximumInterval: Duration
    package let metrics: DomainRuntimeMetricsSink
    package let hostDrainTimeout: Duration
    /// Refuses durable replacements that would discard workspace bytes without a verified recovery
    /// backup (#335). Nil disables the obligation (tests and hosts with no lossy decoder).
    package let durableReplacementGuard: DomainDurableReplacementGuard?

    package init(
        mode: DomainRuntimeMode,
        profileIdentifier: String,
        storageDirectory: URL,
        workspaceStorageDirectory: URL? = nil,
        eventDirectory: URL,
        temporaryDirectory: URL,
        legacyRuntimeDefaults: [String: Data] = [:],
        externalReloadInterval: Duration? = .seconds(1),
        externalReloadMaximumInterval: Duration = .seconds(30),
        metrics: DomainRuntimeMetricsSink = .disabled,
        hostDrainTimeout: Duration = .seconds(5),
        metadataPathPolicy: AppMetadataPathPolicy? = nil,
        durableReplacementGuard: DomainDurableReplacementGuard? = nil
    ) {
        self.metadataPathPolicy = metadataPathPolicy
        self.durableReplacementGuard = durableReplacementGuard
        self.mode = mode
        self.profileIdentifier = profileIdentifier
        self.storageDirectory = storageDirectory
        self.workspaceStorageDirectory = workspaceStorageDirectory
            ?? storageDirectory.appendingPathComponent("Workspaces", isDirectory: true)
        self.eventDirectory = eventDirectory
        self.temporaryDirectory = temporaryDirectory
        self.legacyRuntimeDefaults = legacyRuntimeDefaults
        self.externalReloadInterval = externalReloadInterval
        self.externalReloadMaximumInterval = externalReloadMaximumInterval
        self.metrics = metrics
        self.hostDrainTimeout = hostDrainTimeout
    }
}

package struct DomainRuntimeIdentity: Hashable, Sendable {
    package let runtimeID: UUID
    package let lifecycleGeneration: UInt64
    package let processID: Int32
    package let mode: DomainRuntimeMode
    package let createdAt: Date

    package init(
        runtimeID: UUID,
        lifecycleGeneration: UInt64,
        processID: Int32,
        mode: DomainRuntimeMode,
        createdAt: Date
    ) {
        self.runtimeID = runtimeID
        self.lifecycleGeneration = lifecycleGeneration
        self.processID = processID
        self.mode = mode
        self.createdAt = createdAt
    }
}

package enum DomainRuntimeLifecycle: String, CaseIterable, Sendable {
    case created
    case starting
    case ready
    case draining
    case stopped
    case degraded
}

package struct DomainRuntimeSnapshot: Sendable {
    package let identity: DomainRuntimeIdentity
    package let lifecycle: DomainRuntimeLifecycle
    package let publicationSequence: UInt64
    package let catalogRevision: UInt64
    package let workspacePublicationSequence: UInt64
    package let workspaceCatalogRevision: UInt64
    package let workspaceHealth: DomainAuthorityHealth
    package let routingRevision: UInt64
    package let agentSessionPersistenceHealth: DomainAgentSessionPersistenceHealth
    package let activityPublicationSequence: UInt64
    package let activeActivityCount: Int
    package let recentTerminalActivityCount: Int
    package let hostLifecycle: MCPDomainHostLifecycle
    package let activeHostInvocationCount: Int
}

package struct DomainShutdownResult: Sendable {
    package let identity: DomainRuntimeIdentity
    package let previousLifecycle: DomainRuntimeLifecycle
    package let finalLifecycle: DomainRuntimeLifecycle
}

package enum DomainRuntimeLifecycleError: Error, Equatable, Sendable {
    case stoppedRuntimeCannotRestart
}

package actor MCPDomainRuntime {
    package nonisolated let identity: DomainRuntimeIdentity
    package nonisolated let configuration: DomainRuntimeConfiguration
    package nonisolated let toolRegistry: MCPDomainToolRegistry
    package nonisolated let domainHost: MCPDomainHost
    package nonisolated let persistenceCoordinator: DomainPersistenceCoordinator
    package nonisolated let workspaceStore: DomainWorkspaceStore
    package nonisolated let contextStore: DomainContextStore
    package nonisolated let workspaceRuntimeRegistry: DomainWorkspaceRuntimeRegistry
    package nonisolated let routingCoordinator: DomainRoutingCoordinator
    package nonisolated let standaloneScopeCoordinator: DomainStandaloneScopeCoordinator
    package nonisolated let readSideEffectCoordinator: DomainReadSideEffectCoordinator
    package nonisolated let mutationPolicyStore: DomainMutationPolicyStore
    package nonisolated let mutationApprovalBroker: DomainMutationApprovalBroker
    package nonisolated let mutationJournal: DomainMutationJournal
    package nonisolated let protectedMutationProvider: MCPDomainProtectedMutationToolProvider
    package nonisolated let agentSessionStore: DomainAgentRunSessionStore
    package nonisolated let agentSessionLinkAuthority: DomainAgentSessionLinkAuthority
    package nonisolated let agentWorktreeBindingStore: DomainAgentWorktreeBindingStore
    package nonisolated let interactionBroker: DomainInteractionBroker
    package nonisolated let activityCenter: DomainActivityCenter
    package nonisolated let credentialEnvelopeStore: DomainCredentialEnvelopeStore
    package nonisolated let longRunningToolProvider: MCPDomainLongRunningToolProvider

    private struct ShutdownHookState {
        var stopped = false
        var hooks: [UUID: @Sendable () async -> Void] = [:]
    }

    private nonisolated let shutdownHooksLock = OSAllocatedUnfairLock(initialState: ShutdownHookState())
    private let workspaceAuthority: DomainWorkspaceContextAuthority
    private var lifecycle: DomainRuntimeLifecycle = .created
    private var publicationSequence: UInt64 = 0
    private var startTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?
    private var externalReloadTask: Task<Void, Never>?

    package init(
        configuration: DomainRuntimeConfiguration,
        runtimeID: UUID = UUID(),
        lifecycleGeneration: UInt64 = 1,
        processID: Int32 = ProcessInfo.processInfo.processIdentifier,
        createdAt: Date = Date(),
        registryID: UUID = UUID(),
        prepareChildLaunch: @escaping MCPDomainLongRunningToolProvider.PrepareChildLaunch = { _, _, _ in nil },
        resolveChildLaunchPlan: MCPDomainLongRunningToolProvider.ResolveChildLaunchPlan? = nil,
        prepareChildLaunches: MCPDomainLongRunningToolProvider.PrepareChildLaunches? = nil,
        revokeChildLaunches: MCPDomainLongRunningToolProvider.RevokeChildLaunches? = nil
    ) {
        self.configuration = configuration
        let runtimeIdentity = DomainRuntimeIdentity(
            runtimeID: runtimeID,
            lifecycleGeneration: lifecycleGeneration,
            processID: processID,
            mode: configuration.mode,
            createdAt: createdAt
        )
        identity = runtimeIdentity
        toolRegistry = MCPDomainToolRegistry(registryID: registryID)

        let persistence = DomainPersistenceCoordinator(
            configuration: configuration,
            identity: runtimeIdentity
        )
        persistenceCoordinator = persistence
        let authority = DomainWorkspaceContextAuthority(
            identity: runtimeIdentity,
            persistence: persistence,
            metrics: configuration.metrics
        )
        workspaceAuthority = authority
        let workspaceStore = DomainWorkspaceStore(authority: authority)
        let contextStore = DomainContextStore(authority: authority)
        self.workspaceStore = workspaceStore
        self.contextStore = contextStore
        workspaceRuntimeRegistry = DomainWorkspaceRuntimeRegistry()
        let routingCoordinator = DomainRoutingCoordinator(
            identity: runtimeIdentity,
            contextStore: contextStore,
            metrics: configuration.metrics
        )
        self.routingCoordinator = routingCoordinator
        standaloneScopeCoordinator = DomainStandaloneScopeCoordinator(
            identity: runtimeIdentity,
            workspaceStore: workspaceStore,
            contextStore: contextStore,
            routingCoordinator: routingCoordinator
        )
        domainHost = MCPDomainHost(
            identity: runtimeIdentity,
            registry: toolRegistry,
            routingCoordinator: routingCoordinator,
            metrics: configuration.metrics
        )
        readSideEffectCoordinator = DomainReadSideEffectCoordinator(identity: runtimeIdentity)
        let mutationPolicyStore = DomainMutationPolicyStore(
            persistence: persistence,
            identity: runtimeIdentity,
            profileIdentifier: configuration.profileIdentifier
        )
        self.mutationPolicyStore = mutationPolicyStore
        mutationApprovalBroker = DomainMutationApprovalBroker()
        let mutationJournal = DomainMutationJournal(
            persistence: persistence,
            profileIdentifier: configuration.profileIdentifier,
            createdAt: createdAt
        )
        self.mutationJournal = mutationJournal
        protectedMutationProvider = MCPDomainProtectedMutationToolProvider(
            policyStore: mutationPolicyStore,
            journal: mutationJournal
        )
        agentSessionStore = DomainAgentRunSessionStore(
            identity: runtimeIdentity,
            persistence: persistence,
            profileIdentifier: configuration.profileIdentifier
        )
        // Never persisted: oversight links are live-only and must not survive a restart.
        agentSessionLinkAuthority = DomainAgentSessionLinkAuthority(identity: runtimeIdentity)
        agentWorktreeBindingStore = DomainAgentWorktreeBindingStore(
            persistence: persistence,
            profileIdentifier: configuration.profileIdentifier
        )
        let interactionBroker = DomainInteractionBroker()
        let activityCenter = DomainActivityCenter(identity: runtimeIdentity)
        let credentialEnvelopeStore = DomainCredentialEnvelopeStore(identity: runtimeIdentity)
        self.interactionBroker = interactionBroker
        self.activityCenter = activityCenter
        self.credentialEnvelopeStore = credentialEnvelopeStore
        if let resolveChildLaunchPlan, let prepareChildLaunches, let revokeChildLaunches {
            longRunningToolProvider = MCPDomainLongRunningToolProvider(
                identity: runtimeIdentity,
                policyStore: mutationPolicyStore,
                interactionBroker: interactionBroker,
                activityCenter: activityCenter,
                resolveChildLaunchPlan: resolveChildLaunchPlan,
                prepareChildLaunches: prepareChildLaunches,
                revokeChildLaunches: revokeChildLaunches
            )
        } else {
            longRunningToolProvider = MCPDomainLongRunningToolProvider(
                identity: runtimeIdentity,
                policyStore: mutationPolicyStore,
                interactionBroker: interactionBroker,
                activityCenter: activityCenter,
                prepareChildLaunch: prepareChildLaunch
            )
        }
    }

    package func start() async throws {
        switch lifecycle {
        case .created:
            lifecycle = .starting
            publishSnapshot()
            let authority = workspaceAuthority
            startTask = Task { await authority.bootstrap() }
        case .starting:
            break
        case .ready, .degraded:
            return
        case .draining, .stopped:
            throw DomainRuntimeLifecycleError.stoppedRuntimeCannotRestart
        }
        await startTask?.value
        await mutationPolicyStore.bootstrap()
        await agentSessionStore.bootstrap()
        await agentWorktreeBindingStore.bootstrap()
        guard lifecycle == .starting else { return }
        startTask = nil
        let workspaceSnapshot = await workspaceAuthority.snapshot()
        let agentSessions = await agentSessionStore.snapshot()
        guard lifecycle == .starting else { return }
        lifecycle = workspaceSnapshot.health.acceptsMutations && agentSessions.persistenceHealth == .ready
            ? .ready
            : .degraded
        publishSnapshot()
        startExternalReloadPollingIfNeeded()
    }

    /// Registers a runtime-scoped cleanup hook invoked automatically when `shutdown()` runs
    /// (for example, to tear down process-owned `WorkspaceRuntimeRegistry` or catalog caches).
    @discardableResult
    package nonisolated func registerShutdownHook(
        _ hook: @escaping @Sendable () async -> Void
    ) -> UUID {
        let id = UUID()
        let alreadyStopped = shutdownHooksLock.withLock { state -> Bool in
            if state.stopped { return true }
            state.hooks[id] = hook
            return false
        }
        if alreadyStopped {
            Task { await hook() }
        }
        return id
    }

    package nonisolated func unregisterShutdownHook(_ id: UUID) {
        shutdownHooksLock.withLock { state in
            _ = state.hooks.removeValue(forKey: id)
        }
    }

    package func shutdown() async -> DomainShutdownResult {
        let previousLifecycle = lifecycle
        if let shutdownTask {
            await shutdownTask.value
        } else if lifecycle != .stopped {
            lifecycle = .draining
            let task = Task { await self.finishShutdown() }
            shutdownTask = task
            await task.value
        }
        return DomainShutdownResult(identity: identity, previousLifecycle: previousLifecycle, finalLifecycle: .stopped)
    }

    private func finishShutdown() async {
        startTask?.cancel()
        startTask = nil
        publishSnapshot()
        externalReloadTask?.cancel()
        externalReloadTask = nil
        // Phase one must precede the host drain so parked oversight waits resume while their MCP
        // invocations can still settle. Waking them only after the host cancelled those invocations
        // would strand every continuation.
        await agentSessionLinkAuthority.beginDrain()
        _ = await domainHost.drain(timeout: configuration.hostDrainTimeout)
        // Phase two clears links/cursors/ledger/subscribers and advances the runtime generation.
        await agentSessionLinkAuthority.finishShutdown()
        await mutationApprovalBroker.shutdown()
        await interactionBroker.shutdown()
        _ = await agentSessionStore.shutdown()
        await activityCenter.shutdown()
        await credentialEnvelopeStore.shutdown()
        await readSideEffectCoordinator.shutdown()
        await routingCoordinator.shutdown()
        let hooks = shutdownHooksLock.withLock { state -> [@Sendable () async -> Void] in
            state.stopped = true
            let registered = Array(state.hooks.values)
            state.hooks.removeAll()
            return registered
        }
        for hook in hooks {
            await hook()
        }
        await workspaceRuntimeRegistry.shutdown()
        lifecycle = .stopped
        shutdownTask = nil
        publishSnapshot()
    }

    package func snapshot() async -> DomainRuntimeSnapshot {
        let catalog = await toolRegistry.snapshot()
        let workspaces = await workspaceAuthority.snapshot()
        let routing = await routingCoordinator.snapshot()
        let agentSessions = await agentSessionStore.snapshot()
        let activities = await activityCenter.snapshot()
        let host = await domainHost.snapshot()
        return DomainRuntimeSnapshot(
            identity: identity,
            lifecycle: lifecycle,
            publicationSequence: publicationSequence,
            catalogRevision: catalog.revision,
            workspacePublicationSequence: workspaces.publicationSequence,
            workspaceCatalogRevision: workspaces.catalogRevision,
            workspaceHealth: workspaces.health,
            routingRevision: routing.revision,
            agentSessionPersistenceHealth: agentSessions.persistenceHealth,
            activityPublicationSequence: activities.publicationSequence,
            activeActivityCount: activities.active.count,
            recentTerminalActivityCount: activities.recentTerminal.count,
            hostLifecycle: host.lifecycle,
            activeHostInvocationCount: host.activeInvocationCount
        )
    }

    private func startExternalReloadPollingIfNeeded() {
        guard externalReloadTask == nil,
              let minimumInterval = configuration.externalReloadInterval
        else { return }
        let maximumInterval = max(
            minimumInterval,
            configuration.externalReloadMaximumInterval
        )
        externalReloadTask = Task { [weak self] in
            var interval = minimumInterval
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                let activity = await workspaceStore.reloadExternalChanges()
                await synchronizeLifecycleWithWorkspaceHealth()
                interval = switch activity {
                case .changed:
                    minimumInterval
                case .unchanged, .recoveryPending:
                    min(interval * 2, maximumInterval)
                }
            }
        }
    }

    private func synchronizeLifecycleWithWorkspaceHealth() async {
        guard lifecycle == .ready || lifecycle == .degraded else { return }
        let snapshot = await workspaceAuthority.snapshot()
        let next: DomainRuntimeLifecycle = snapshot.health.acceptsMutations ? .ready : .degraded
        guard lifecycle == .ready || lifecycle == .degraded, next != lifecycle else { return }
        lifecycle = next
        publishSnapshot()
    }

    private func publishSnapshot() {
        publicationSequence &+= 1
    }
}
