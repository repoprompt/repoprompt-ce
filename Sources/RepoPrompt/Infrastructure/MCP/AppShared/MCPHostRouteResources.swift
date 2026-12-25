import Foundation
import Logging
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptWorkspaceContext

@MainActor
protocol MCPDiscoveryRegistration: AnyObject {
    var policyID: UUID? { get }
    var toolSupport: MCPRouteToolSupport { get }
    func accepts(_ connection: MCPHostRouteResources.FileReadConnection) -> Bool
    func blocksSettlement(of owner: ObjectIdentifier) -> Bool
    func validatedLookup() async throws -> WorkspaceLookupContext
    func execute(name: String, args: [String: Value], invocation: ToolInvocationContext) async throws -> Value
    func didCommit(connectionID: UUID, receipt: MCPRunRoutingCleanupReceipt)
    func detach(connectionID: UUID, close: MCPConnectionCloseContext, delivery: MCPResponseDeliverySnapshot?) -> Bool
}

/// Concrete route resources, independent of a server/presentation VM. DomainRoutingCoordinator
/// and the domain tool registry remain the authorities; this owner retains their exact receipts.
/// Closing admission never cancels tools or claims that a run has drained.
@MainActor
final class MCPHostRouteResources {
    enum RegistrationFailure: Error { case closing, wrongRoute, differentCatalog }

    struct ConnectionKey: Hashable {
        let owner: ObjectIdentifier
        let connectionID: UUID
    }

    func connectionKey(_ connectionID: UUID) -> ConnectionKey {
        .init(owner: ObjectIdentifier(self), connectionID: connectionID)
    }

    struct ProviderContext {
        let snapshot: MCPTabContextSnapshot
        let isCurrent: @MainActor @Sendable () -> Bool
        let validateCarrier: @MainActor @Sendable () async -> Bool
    }

    typealias ProviderContextResolver = @MainActor @Sendable () async -> ProviderContext?
    typealias ProviderContextSource = @MainActor @Sendable (_ runID: UUID, _ tabID: UUID?) -> ProviderContextResolver?

    enum ProviderContextAdmission {
        case compatibility
        case refused
        case canonical(ProviderContextResolver)
    }

    struct PolicyContextInstallation {
        let token: MCPRunRouteBindings.PendingPolicyToken
        let workspaceID: UUID?
        let tabID: UUID?
    }

    /// The catalog's actual context owner supplies these operations. No window lookup is part of
    /// registration or teardown; the original route and token are passed to every operation.
    struct RunRouting {
        let install: @MainActor (MCPHostRouteResources, MCPRunRoutingCleanupReceipt, UUID, String?, UUID?) -> PolicyContextInstallation?
        let rollback: @MainActor (MCPHostRouteResources, MCPRunRouteBindings.PendingPolicyToken, String?, UUID?) -> MCPRunRouteBindings.PendingPolicyRollbackResult?
        let removeContext: @MainActor (MCPHostRouteResources, MCPRunRoutingCleanupReceipt, UUID) -> Void
    }

    private struct RetainedConnection {
        let registration: DomainConnectionRegistration
        let policyID: UUID?
    }

    let identity: MCPHostRouteIdentity
    let coordinator: DomainRoutingCoordinator?
    let domainRuntime: MCPDomainRuntime
    private let logger = Logger(label: "com.repoprompt.mcp.host-route")
    nonisolated let runRouteBindings: MCPRunRouteBindings
    var contextBuilderRuns: [UUID: any MCPDiscoveryRegistration] = [:]
    nonisolated let toolExecutionRuntime = MCPToolExecutionRuntime()
    var readFileAutoSelectionCoordinator: MCPReadFileAutoSelectionCoordinator?
    private var ownerLifetime: MCPRunRouteBindings.OwnerLifetime?
    private(set) var isClosing = false {
        willSet { if newValue { runRouteBindings.withdrawStartupCatalog() } }
    }

    var descriptor: DomainWindowDescriptor? {
        willSet {
            if newValue?.generation != descriptor?.generation || newValue?.isClosing == true {
                runRouteBindings.withdrawStartupCatalog()
            }
        }
    }

    struct ModelEndpoint {
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let writer: AgentSessionRuntimeStore.WriterIdentity
    }

    private(set) var modelEndpointForTab: (@MainActor (UUID) -> ModelEndpoint?)?

    func installModelEndpointResolver(_ resolve: @escaping @MainActor (UUID) -> ModelEndpoint?) {
        precondition(identity.kind == .independent && modelEndpointForTab == nil && !isClosing)
        precondition(!runRouteBindings.hasRetainedCleanupOwnership)
        modelEndpointForTab = resolve
    }

    private var connections: [UUID: RetainedConnection] = [:]

    @discardableResult
    private func replaceConnection(_ connectionID: UUID, with retained: RetainedConnection?) -> RetainedConnection? {
        let previous = if let retained {
            connections.updateValue(retained, forKey: connectionID)
        } else {
            connections.removeValue(forKey: connectionID)
        }
        if let sample = runRouteBindings.startupCatalogs.withLock({ $0[connectionID] }),
           retained?.policyID != sample.policyID
        {
            runRouteBindings.withdraw(sample)
        }
        return previous
    }

    private var registrationTask: Task<DomainWindowDescriptor?, Never>?
    private var closeTask: Task<Void, Never>?
    private var catalogTransitionTail: Task<Void, Never>?
    private(set) var catalogHandle: MCPDomainToolRegistrationHandle? {
        willSet { runRouteBindings.withdrawStartupCatalog() }
    }

    private var catalog: MCPAppToolCatalogRegistration?
    var usesHostCapabilities: Bool {
        catalog?.ownsHostInteractions == true
    }

    private var runRouting: RunRouting?
    private(set) var providerContextSource: ProviderContextSource?
    /// Only an entered context/mapping producer retains its original physical cleanup adapter.
    /// Catalog construction alone must not keep a presentation VM alive.
    private var contextCleanupOwner: AnyObject?

    var readSideEffectCoordinator: DomainReadSideEffectCoordinator {
        domainRuntime.readSideEffectCoordinator
    }

    func fileReadContextIsCurrent(_ original: MCPTabContextSnapshot, connectionID: UUID) -> Bool {
        guard !isClosing, let current = runRouteBindings.tabContextByConnectionID[connectionID] else { return false }
        return current.windowID == original.windowID && current.workspaceID == original.workspaceID
            && current.tabID == original.tabID && current.runID == original.runID
            && current.savedCarrierSessionID == original.savedCarrierSessionID
            && current.runAttemptIDAtBinding == original.runAttemptIDAtBinding
            && current.modelWriterAtBinding == original.modelWriterAtBinding
            && current.readFileAutoSelectionGeneration == original.readFileAutoSelectionGeneration
            && current.routeOwnerIdentity == original.routeOwnerIdentity
            && current.fileToolAuthoritySourceIdentity == original.fileToolAuthoritySourceIdentity
    }

    @MainActor
    struct FileReadConnection {
        let context: DomainContextIdentity
        fileprivate let registration: DomainConnectionRegistration
        fileprivate let policyID: UUID?
        fileprivate let tab: MCPTabContextSnapshot

        var savedCarrierSessionID: UUID? {
            tab.savedCarrierSessionID
        }

        var runID: UUID? {
            tab.runID
        }

        var runAttemptIDAtBinding: UUID? {
            tab.runAttemptIDAtBinding
        }

        var connectionID: UUID {
            registration.connectionID
        }

        var writerAtBinding: AgentSessionRuntimeStore.WriterIdentity? {
            if case let .captured(identity) = tab.modelWriterAtBinding { return identity }
            return nil
        }

        var lookupSource: AgentWorkspaceLookupContextSource {
            .init(activeAgentSessionID: tab.activeAgentSessionID, worktreeBindingState: tab.worktreeBindingState)
        }
    }

    /// Capture the current connection before selection or domain reads can suspend, and use its
    /// bound tab for the entire invocation. The route's active presentation is irrelevant here.
    func fileReadConnection(metadata: MCPRequestMetadata, workspaceID expectedWorkspaceID: UUID? = nil) throws -> FileReadConnection {
        guard !isClosing, let connectionID = metadata.connectionID,
              let retained = connections[connectionID],
              let routed = runRouteBindings.tabContextByConnectionID[connectionID],
              metadata.windowID == identity.routeID,
              routed.windowID == identity.routeID, routed.routeOwnerIdentity == ObjectIdentifier(self),
              let workspaceID = routed.workspaceID, expectedWorkspaceID.map({ $0 == workspaceID }) ?? true,
              runRouteBindings.connectionIDToRunID[connectionID].map({ $0 == routed.runID }) ?? true,
              metadata.tabContextHint.map({ $0.tabID == routed.tabID && ($0.workspaceID == nil || $0.workspaceID == workspaceID) }) ?? true
        else { throw MCPFileToolAuthorityFailure.unavailable }
        return FileReadConnection(
            context: .init(workspaceID: workspaceID, contextID: routed.tabID),
            registration: retained.registration, policyID: retained.policyID, tab: routed
        )
    }

    func discoveryRun(_ metadata: MCPRequestMetadata) -> (any MCPDiscoveryRegistration)? {
        guard !contextBuilderRuns.isEmpty, let connection = try? fileReadConnection(metadata: metadata) else { return nil }
        return discoveryRun(connection)
    }

    func discoveryRun(_ connection: FileReadConnection) -> (any MCPDiscoveryRegistration)? {
        guard let id = connection.runID, let registration = contextBuilderRuns[id],
              let policyID = registration.policyID, policyID == connection.policyID,
              fileReadConnectionIsCurrent(connection), registration.accepts(connection) else { return nil }
        return registration
    }

    func fileReadConnectionIsCurrent(_ connection: FileReadConnection) -> Bool {
        let connectionID = connection.registration.connectionID
        guard let retained = connections[connectionID] else { return false }
        return retained.registration == connection.registration && retained.policyID == connection.policyID
            && fileReadContextIsCurrent(connection.tab, connectionID: connectionID)
            && (runRouteBindings.connectionIDToRunID[connectionID].map { $0 == connection.tab.runID } ?? true)
    }

    func fileReadHandle(for connection: FileReadConnection) async throws -> DomainReadContextHandle {
        guard let coordinator else { throw MCPFileToolAuthorityFailure.unavailable }
        guard fileReadConnectionIsCurrent(connection) else { throw MCPFileToolAuthorityFailure.superseded }
        let handle = try await coordinator.resolveReadContext(connection: connection.registration)
        guard fileReadConnectionIsCurrent(connection), handle.context == connection.context,
              MCPServerViewModel.domainReadBindingSatisfiesRequestedRun(requestedRunID: connection.tab.runID, resolvedBindingKind: handle.bindingKind)
        else { throw MCPFileToolAuthorityFailure.superseded }
        if let sessionID = connection.savedCarrierSessionID, let runID = connection.runID {
            guard handle.bindingKind == .savedRunScoped(runID: runID, sessionID: sessionID) else {
                throw MCPFileToolAuthorityFailure.superseded
            }
        }
        return handle
    }

    func drainFileReadSelection(for connection: FileReadConnection, requirement: MCPReadFileAutoSelectionCoordinator.DrainRequirement = .canonicalSelection) async throws {
        let context = connection.tab
        let connectionID = connection.registration.connectionID
        let key = MCPReadFileAutoSelectionCoordinator.ContextKey(
            windowID: context.windowID, workspaceID: context.workspaceID, tabID: context.tabID,
            route: .bound(connectionID: connectionID, runID: context.runID),
            bindingGeneration: context.readFileAutoSelectionGeneration, routeOwnerIdentity: context.routeOwnerIdentity
        )
        guard let coordinator = readFileAutoSelectionCoordinator else { return }
        var keys: [MCPReadFileAutoSelectionCoordinator.ContextKey] = []
        if let lineage = runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID[connectionID],
           lineage.successorKey == key, let runID = context.runID,
           runRouteBindings.connectionIDByRunID[runID] == connectionID,
           runRouteBindings.connectionIDToRunID[connectionID] == runID
        {
            keys = lineage.predecessorKeys
        }
        for candidate in keys + [key] {
            guard fileReadConnectionIsCurrent(connection) else { throw MCPFileToolAuthorityFailure.superseded }
            try await MCPServerViewModel.requireReadFileAutoSelectionPrerequisite {
                await coordinator.drain(requirement, for: candidate)
            }
        }
    }

    var hasCurrentModelCatalogRoute: Bool {
        !isClosing && catalogHandle != nil && AppDomainRuntimeComposition.shared.hasRecordedRouteResources(self, in: domainRuntime)
    }

    var historyWorkspaceLocations: HistoryWorkspaceLocationResolver {
        .init(workspaceStore: { [domainRuntime] in domainRuntime.workspaceStore })
    }

    func retainContextCleanupOwner(_ owner: AnyObject) -> Bool {
        guard contextCleanupOwner == nil || contextCleanupOwner === owner else { return false }
        contextCleanupOwner = owner
        return true
    }

    private var presentationRevision: UInt64 = 0
    private var routingPublicationTail: Task<Void, Never>?

    let isLeaseManaged: Bool

    convenience init(
        identity: MCPHostRouteIdentity,
        coordinator: DomainRoutingCoordinator?,
        runtime: MCPDomainRuntime = AppDomainRuntimeComposition.shared.runtime
    ) {
        self.init(identity: identity, coordinator: coordinator, runtime: runtime, isLeaseManaged: false)
    }

    private init(
        identity: MCPHostRouteIdentity, coordinator: DomainRoutingCoordinator?,
        runtime: MCPDomainRuntime, isLeaseManaged: Bool
    ) {
        self.isLeaseManaged = isLeaseManaged
        self.identity = identity
        self.coordinator = coordinator
        precondition(coordinator == nil || coordinator === runtime.routingCoordinator, "A route must use one domain runtime")
        domainRuntime = runtime
        let lifetime = MCPRunRouteBindings.OwnerLifetime()
        ownerLifetime = lifetime
        runRouteBindings = MCPRunRouteBindings(ownerLifetime: lifetime)
    }

    /// The domain protocol still calls its route slots "windows". This allocates only a routing
    /// descriptor, never a WindowState, UI registration, workspace projection or window selector.
    func scheduleRegistration(workspaceID: UUID?, contextID: UUID?, revision: UInt64) {
        guard let coordinator, !isClosing, descriptor == nil, registrationTask == nil else { return }
        let routeID = identity.routeID
        registrationTask = Task {
            let outcome = await coordinator.openWindow(
                windowID: routeID, activeWorkspaceID: workspaceID, activeContextID: contextID,
                presentationRevision: revision, operationID: UUID()
            )
            return outcome.snapshot.windows.first { $0.windowID == routeID }
        }
    }

    func ensureRegistered(workspaceID: UUID?, contextID: UUID?, revision: UInt64) async -> DomainWindowDescriptor? {
        guard !isClosing else { return nil }
        if let descriptor { return descriptor }
        scheduleRegistration(workspaceID: workspaceID, contextID: contextID, revision: revision)
        guard let task = registrationTask else { return nil }
        let registered = await task.value
        // Close joins this very task and retracts its receipt. A late waiter cannot resurrect it.
        guard !isClosing else { return nil }
        registrationTask = nil
        descriptor = registered
        AppDomainRuntimeComposition.shared.recordRouteResources(self, in: domainRuntime)
        return registered
    }

    /// Publish against this route's descriptor, never a successor presentation's route.
    /// The tail serializes binding and release effects and is joined by route teardown.
    func publishBinding(connectionID: UUID, context: MCPTabContextSnapshot, cleanupReceipt: MCPRunRoutingCleanupReceipt? = nil) {
        let ownership = cleanupReceipt?.mappingOwnership ?? runRouteBindings.cleanupOwnership(for: connectionID)
        guard !isClosing, ownership?.isConsumed != true else { return }
        if let cleanupReceipt {
            recordModelWriterForBinding(cleanupReceipt, connectionID: connectionID, published: context)
        }
        guard let coordinator else { return }
        if presentationRevision < .max { presentationRevision += 1 }
        let revision = presentationRevision
        let binding: DomainBinding = if let workspaceID = context.workspaceID {
            if let runID = context.runID, let sessionID = context.savedCarrierSessionID {
                .savedRunScoped(runID: runID, context: .init(workspaceID: workspaceID, contextID: context.tabID), sessionID: sessionID)
            } else if let runID = context.runID {
                identity.kind == .independent && isLeaseManaged
                    ? .canonicalRunScoped(runID: runID, context: .init(workspaceID: workspaceID, contextID: context.tabID))
                    : .runScoped(runID: runID, context: .init(workspaceID: workspaceID, contextID: context.tabID))
            } else {
                .context(DomainContextIdentity(workspaceID: workspaceID, contextID: context.tabID), explicit: context.explicitlyBound)
            }
        } else {
            .appPresentationWindow(context.windowID)
        }
        let predecessor = routingPublicationTail
        routingPublicationTail = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self, !isClosing, ownership?.isConsumed != true else { return }
            guard let descriptor = await ensureRegistered(
                workspaceID: context.workspaceID, contextID: context.tabID, revision: revision
            ), !isClosing else { return }
            let updatedDescriptor = DomainWindowDescriptor(
                windowID: descriptor.windowID, generation: descriptor.generation,
                activeWorkspaceID: context.workspaceID, activeContextID: context.tabID,
                isClosing: false, presentationRevision: revision
            )
            let updated = await coordinator.registerWindow(updatedDescriptor, operationID: UUID())
            guard !isClosing, updated.disposition != .staleGeneration else { return }
            self.descriptor = updated.snapshot.windows.first { $0.windowID == self.identity.routeID }
            guard ownership?.isConsumed != true else { return }
            // A new owned policy gets a new domain connection generation, even when the numeric
            // connection/run IDs are reused. Old route cleanup then cannot retract its successor.
            var registration: DomainConnectionRegistration?
            if let ownership {
                if connections[connectionID]?.policyID == ownership.policyID {
                    registration = connections[connectionID]?.registration
                }
            } else {
                registration = updated.snapshot.connections.first {
                    $0.registration.connectionID == connectionID
                }?.registration
            }
            if registration == nil {
                let registered = await coordinator.registerConnection(connectionID: connectionID, operationID: UUID())
                registration = registered.snapshot.connections.first {
                    $0.registration.connectionID == connectionID
                }?.registration
            }
            guard let registration else { return }
            replaceConnection(connectionID, with: RetainedConnection(registration: registration, policyID: ownership?.policyID))
            guard !isClosing, ownership?.isConsumed != true else { return }
            let bound = await coordinator.bind(connection: registration, binding: binding, operationID: UUID())
            if bound.disposition != .applied, bound.disposition != .unchanged {
                logger.warning("Domain routing bind rejected: \(bound.diagnostic ?? String(describing: bound.disposition))")
            }
        }
    }

    func publishRelease(connectionID: UUID) {
        let ownership = runRouteBindings.cleanupOwnership(for: connectionID)
        let predecessor = routingPublicationTail
        routingPublicationTail = Task { @MainActor in
            await predecessor?.value
            if let ownership {
                guard let retained = self.connections[connectionID], retained.policyID == ownership.policyID else { return }
                self.replaceConnection(connectionID, with: nil)
                await self.releaseConnection(retained.registration)
            } else {
                await self.releaseDisconnectedConnection(connectionID)
            }
        }
    }

    #if DEBUG
        /// Suspend the actual transfer after tentative publication to exercise actor reentrancy.
        var test_beforeDeferredTransportPublication: (@MainActor (MCPRunRoutingCleanupReceipt) async -> Void)?
        var test_beforeConsumeRoutingCleanup: (@MainActor (MCPRunRoutingCleanupReceipt) async -> Void)?
        var test_onDeferredCleanupJoin: (@MainActor () -> Void)?
        var test_afterProcessConnectionTransfer: (@MainActor @Sendable (MCPRunRoutingCleanupReceipt) async -> Void)?
        /// An in-process provider fixture can supply its real socket after the exact policy is armed.
        /// The fixture may stop its own startup, but a successful hook never substitutes for route proof.
        // Process identity is supplied only by socket fixtures whose peer PID was admitted via
        // the real network manager. The bootstrap still verifies the original policy and route.
        var test_existingProcessForBootstrap: (@MainActor @Sendable (MCPBootstrapLeaseSpec) async -> MCPRunRoutingProcessRegistration?)?
        var test_afterExpectedPIDPolicyArmed: (@MainActor @Sendable (MCPBootstrapLeaseSpec, MCPRunRoutingCleanupReceipt) async -> Bool)?
    #endif

    /// Join original publications before transferring the existing domain receipt and context.
    /// No new connection generation or catalog lookup is manufactured for a process refresh.
    func transferProcessConnection(_ connectionID: UUID, from origin: MCPRunRoutingCleanupReceipt, to successor: MCPRunRoutingCleanupReceipt) async -> Bool {
        await settleRoutingPublications()
        let renewal: ProviderContext?
        if origin.usesExplicitProviderContext || successor.usesExplicitProviderContext {
            guard origin.usesExplicitProviderContext, successor.usesExplicitProviderContext,
                  let resolver = successor.providerContextResolver, let context = await resolver(),
                  await context.validateCarrier() else { return false }
            renewal = context
        } else {
            renewal = nil
        }
        guard !isClosing, origin.routeOwner === self, successor.routeOwner === self,
              coordinator == nil || connections[connectionID]?.policyID == origin.policyID else { return false }
        if let renewal {
            let next = renewal.snapshot
            guard renewal.isCurrent(), let previous = runRouteBindings.tabContextByConnectionID[connectionID],
                  previous.routeOwnerIdentity == ObjectIdentifier(self), next.windowID == identity.routeID,
                  previous.windowID == next.windowID, previous.runID == origin.runID, next.runID == origin.runID,
                  previous.tabID == next.tabID, previous.workspaceID == next.workspaceID,
                  previous.activeAgentSessionID == next.activeAgentSessionID,
                  previous.savedCarrierSessionID == next.savedCarrierSessionID,
                  previous.worktreeBindingState.bindings == next.worktreeBindingState.bindings,
                  case let .captured(previousWriter) = previous.modelWriterAtBinding,
                  case let .captured(nextWriter) = next.modelWriterAtBinding, previousWriter == nextWriter
            else { return false }
        }
        guard runRouteBindings.transferProcessConnection(connectionID, from: origin, to: successor) else { return false }
        if let renewal { renewProviderAttempt(connectionID: connectionID, attemptID: renewal.snapshot.runAttemptIDAtBinding) }
        if let retained = connections[connectionID] {
            replaceConnection(connectionID, with: RetainedConnection(registration: retained.registration, policyID: successor.policyID))
        }
        #if DEBUG
            await test_afterProcessConnectionTransfer?(successor)
        #endif
        return true
    }

    /// A provider-initiated turn uses an existing process registration, not a policy minted
    /// by a presenter. Only its admitted writer may renew the attempt on that connection.
    func renewAdoptedProviderAttempt(
        runID: UUID, tabID: UUID, writer: AgentSessionRuntimeStore.WriterIdentity,
        attemptID: UUID, receipts: [MCPRunRoutingCleanupReceipt]
    ) -> Bool {
        guard identity.kind == .independent, !isClosing,
              let connectionID = runRouteBindings.connectionID(forRunID: runID),
              let ownership = runRouteBindings.cleanupOwnership(for: connectionID),
              receipts.contains(where: {
                  !$0.isConsumed && $0.routeOwner === self && $0.routeID == identity.routeID
                      && $0.runID == runID && $0.policyID == ownership.policyID
              }),
              let previous = runRouteBindings.tabContextByConnectionID[connectionID],
              previous.routeOwnerIdentity == ObjectIdentifier(self), previous.windowID == identity.routeID,
              previous.runID == runID, previous.tabID == tabID, previous.workspaceID == writer.workspaceID,
              previous.activeAgentSessionID == writer.sessionID,
              case let .captured(boundWriter) = previous.modelWriterAtBinding, boundWriter == writer
        else { return false }
        renewProviderAttempt(connectionID: connectionID, attemptID: attemptID)
        return true
    }

    private func renewProviderAttempt(connectionID: UUID, attemptID: UUID?) {
        guard var context = runRouteBindings.tabContextByConnectionID[connectionID],
              context.runAttemptIDAtBinding != attemptID else { return }
        readFileAutoSelectionCoordinator?.invalidate(
            context: runRouteBindings.readFileAutoSelectionContextKey(connectionID: connectionID, context: context)
        )
        runRouteBindings.nextReadFileAutoSelectionBindingGeneration &+= 1
        context.readFileAutoSelectionGeneration = runRouteBindings.nextReadFileAutoSelectionBindingGeneration
        context.runAttemptIDAtBinding = attemptID
        runRouteBindings.tabContextByConnectionID[connectionID] = context
        runRouteBindings.readFileAutoSelectionHandoverLineageByConnectionID.removeValue(forKey: connectionID)
    }

    func installProviderContextSource(_ source: @escaping ProviderContextSource) {
        precondition(identity.kind == .independent && providerContextSource == nil)
        precondition(!isClosing && !runRouteBindings.hasRetainedCleanupOwnership)
        providerContextSource = source
        runRouting = nil
    }

    func admitProviderContext(
        runID: UUID, tabID: UUID?, originatingContextSource: ProviderContextSource? = nil
    ) -> ProviderContextAdmission {
        guard !isClosing else { return .refused }
        guard let providerContextSource = originatingContextSource ?? providerContextSource else { return .compatibility }
        guard let resolve = providerContextSource(runID, tabID) else { return .refused }
        return .canonical(resolve)
    }

    func installPendingPolicy(
        _ receipt: MCPRunRoutingCleanupReceipt, connectionID: UUID, clientName: String?, tabID: UUID?,
        deferredBinding: ServerNetworkManager.DeferredTransport.Binding? = nil
    ) async -> PolicyContextInstallation? {
        guard !isClosing, !receipt.isConsumed, receipt.routeOwner === self else { return nil }
        // The receipt selects the originating adapter, even on a shared physical route.
        if let resolve = receipt.providerContextResolver {
            guard let context = await resolve() else { return nil }
            if let deferredBinding, ServerNetworkManager.DeferredTransport.Binding(context.snapshot) != deferredBinding { return nil }
            return installProviderContext(context, receipt: receipt, connectionID: connectionID, tabID: tabID)
        }
        guard providerContextSource == nil else { return nil }
        return runRouting?.install(self, receipt, connectionID, clientName, tabID)
    }

    func canCommitPendingPolicy(
        _ receipt: MCPRunRoutingCleanupReceipt, token: MCPRunRouteBindings.PendingPolicyToken,
        deferredTransport: ServerNetworkManager.DeferredTransport? = nil,
        startupSocket: MCPRunCatalogSocketIncarnation? = nil,
        admissionRevision: UUID? = nil
    ) async -> Bool {
        func isCurrent() -> Bool {
            !isClosing && receipt.routeOwner === self && !receipt.isConsumed
                && runRouteBindings.cleanupOwnership(for: token.connectionID)?.policyID == receipt.policyID
                && runRouteBindings.isCurrent(token)
        }
        guard isCurrent() else { return false }
        if let validate = token.validateProviderCarrier {
            await settleRoutingPublications()
            guard isCurrent(), await providerBindingIsPublished(receipt, connectionID: token.connectionID),
                  await validate()
            else { return false }
        }
        if let deferredTransport {
            let expectedEndpoint = deferredTransport.route.observerEndpoint
            guard ServerNetworkManager.DeferredTransport.Binding(runRouteBindings.tabContextByConnectionID[token.connectionID]) == deferredTransport.binding,
                  registeredModelObserverEndpoint(
                      registration: receipt, connectionID: token.connectionID,
                      workspaceID: expectedEndpoint.workspaceID, tabID: expectedEndpoint.tabID
                  ) == expectedEndpoint else { return false }
        }
        if let startupSocket, let admissionRevision, isCurrent() {
            publishStartupCatalog(receipt: receipt, socket: startupSocket, admissionRevision: admissionRevision)
        }
        return isCurrent()
    }

    private func providerBindingIsPublished(_ receipt: MCPRunRoutingCleanupReceipt, connectionID: UUID) async -> Bool {
        guard let coordinator else { return true }
        guard let registration = connections[connectionID], registration.policyID == receipt.policyID,
              let context = runRouteBindings.tabContextByConnectionID[connectionID], let workspaceID = context.workspaceID,
              let handle = try? await coordinator.resolveReadContext(connection: registration.registration),
              connections[connectionID]?.registration == registration.registration,
              handle.context == DomainContextIdentity(workspaceID: workspaceID, contextID: context.tabID)
        else { return false }
        let expectedBinding: DomainReadBindingKind = if let sessionID = context.savedCarrierSessionID {
            .savedRunScoped(runID: receipt.runID, sessionID: sessionID)
        } else if identity.kind == .independent, isLeaseManaged {
            .canonicalRunScoped(runID: receipt.runID)
        } else {
            .runScoped(runID: receipt.runID)
        }
        return handle.bindingKind == expectedBinding
    }

    func rollbackPendingPolicy(_ receipt: MCPRunRoutingCleanupReceipt, token: MCPRunRouteBindings.PendingPolicyToken, clientName: String?) -> MCPRunRouteBindings.PendingPolicyRollbackResult? {
        guard receipt.routeOwner === self else { return nil }
        if receipt.providerContextResolver != nil {
            return rollbackProviderContext(receipt, token: token)
        }
        return runRouting?.rollback(self, token, clientName, receipt.routingWaitGeneration)
    }

    func consumeCleanup(_ receipt: MCPRunRoutingCleanupReceipt) async {
        guard receipt.routeOwner === self else { return }
        #if DEBUG
            await test_beforeConsumeRoutingCleanup?(receipt)
        #endif
        runRouteBindings.consumeCleanup(receipt) { connectionID in
            if receipt.providerContextResolver != nil {
                removeProviderContext(connectionID: connectionID, runID: receipt.runID)
                runRouteBindings.presentationWindowByConnection.removeValue(forKey: connectionID)
            } else {
                runRouting?.removeContext(self, receipt, connectionID)
            }
            // The mutable snapshot may already have been consumed by a committed child; its
            // original domain registration still needs release. Repeated release is exact/idempotent.
            publishRelease(connectionID: connectionID)
        }
        await settleRoutingPublications()
        releaseContextOwnerIfUnregisteredAndDrained()
    }

    func settleRoutingPublications() async {
        await routingPublicationTail?.value
    }

    /// Serialize effects even with no VM adapter. Cancelling a waiter does not erase a successful
    /// registration receipt or cancel the independent cleanup owner.
    func registerCatalog(_ catalog: MCPAppToolCatalogRegistration) async throws -> MCPDomainToolRegistrationHandle {
        guard !isClosing else { throw RegistrationFailure.closing }
        let predecessor = catalogTransitionTail
        let task = Task { @MainActor in
            await predecessor?.value
            return try await self.performCatalogRegistration(catalog)
        }
        catalogTransitionTail = Task { _ = await task.result }
        return try await task.value
    }

    private func performCatalogRegistration(_ catalog: MCPAppToolCatalogRegistration) async throws -> MCPDomainToolRegistrationHandle {
        guard !isClosing else { throw RegistrationFailure.closing }
        guard catalog.windowID == identity.routeID else { throw RegistrationFailure.wrongRoute }
        if let installed = self.catalog, installed !== catalog { throw RegistrationFailure.differentCatalog }
        let registration = try await AppDomainRuntimeComposition.shared.register(catalog, in: domainRuntime)
        if isClosing {
            await AppDomainRuntimeComposition.shared.unregister(registration.handle, in: domainRuntime)
            throw RegistrationFailure.closing
        }
        self.catalog = catalog
        runRouting = providerContextSource == nil ? catalog.runRouting : nil
        catalogHandle = registration.handle
        return registration.handle
    }

    var catalogRouteToolSupport: MCPRouteToolSupport? {
        catalog?.routeToolSupport
    }

    func activeRouteToolSupport(connectionID: UUID, discovery: Bool, receipt: MCPRunRoutingCleanupReceipt?) async -> MCPRouteToolSupport {
        guard !isClosing, let handle = catalogHandle, await domainRuntime.toolRegistry.isActive(handle),
              !isClosing, catalogHandle == handle else { return .none }
        if discovery {
            guard let receipt, receipt.routeOwner === self, !receipt.mappingOwnership.isConsumed,
                  let registration = discoveryRun(.init(connectionID: connectionID, clientName: nil, windowID: identity.routeID)),
                  registration.policyID == receipt.policyID else { return .none }
            return registration.toolSupport
        }
        return catalogRouteToolSupport ?? .none
    }

    func hasActiveCatalog() async -> Bool {
        guard let handle = catalogHandle else { return false }
        return await domainRuntime.toolRegistry.isActive(handle)
    }

    func hasHostTransport(_ candidate: MCPService) -> Bool {
        catalog?.hostTransport === candidate
    }

    /// Resolve only through the installed catalog's canonical execution adapter. The caller
    /// still checks the returned writer against the connection's immutable binding receipt.
    func resolveHostModelEndpoint(_ metadata: MCPRequestMetadata) -> ModelEndpoint? {
        guard catalogHandle != nil, !isClosing else { return nil }
        return catalog?.hostModelEndpoint?(metadata)
    }

    func canonicalWorkspaceSnapshots(_ workspaceIDs: Set<UUID>) async -> [UUID: DomainWorkspaceSnapshot] {
        await domainRuntime.workspaceStore.canonicalWorkspaceSnapshots(workspaceIDs)
    }

    var workspaceStorageDirectory: URL {
        domainRuntime.configuration.workspaceStorageDirectory
    }

    var domainRuntimeIdentity: DomainRuntimeIdentity {
        domainRuntime.identity
    }

    var agentRunSessionStore: DomainAgentRunSessionStore {
        domainRuntime.agentSessionStore
    }

    var hostProviderTransport: MCPService? {
        guard !isClosing, catalogHandle != nil else { return nil }
        return catalog?.hostTransport
    }

    /// A child uses the same process authority and listener, but an independent execution
    /// lease and route. This does not issue a child writer or rebind the caller's connection.
    func makeChildExecutionRoute() -> (owner: LeaseOwner, transport: MCPService)? {
        guard identity.kind == .independent, !isClosing, catalogHandle != nil,
              let transport = catalog?.hostTransport else { return nil }
        return (LeaseOwner(identity: MCPRouteIdentityAllocator.allocateHost(), coordinator: coordinator, runtime: domainRuntime), transport)
    }

    /// A provider start, not a window joining or a catalog being registered, requests the
    /// process listener. Transport startup cannot transfer admission to a replacement catalog.
    func ensureHostProviderTransport() async -> Bool {
        guard identity.kind == .independent, !isClosing, !Task.isCancelled,
              let catalog, let handle = catalogHandle, let transport = catalog.hostTransport else { return false }
        let demand: @MainActor @Sendable () async -> Bool = { [weak self] in
            guard let self, !isClosing, !Task.isCancelled, catalogHandle == handle, self.catalog === catalog else { return false }
            return await domainRuntime.toolRegistry.isActive(handle) && catalogHandle == handle
                && self.catalog === catalog && !isClosing && !Task.isCancelled
        }
        do {
            try await transport.start(requiring: demand)
        } catch {
            return false
        }
        return await demand()
    }

    func unregisterCatalog(_ handle: MCPDomainToolRegistrationHandle) async {
        let predecessor = catalogTransitionTail
        let task = Task { @MainActor in
            await predecessor?.value
            await AppDomainRuntimeComposition.shared.unregister(handle, in: self.domainRuntime)
            if self.catalogHandle == handle {
                self.catalogHandle = nil
                self.releaseContextOwnerIfUnregisteredAndDrained()
            }
        }
        catalogTransitionTail = task
        await task.value
    }

    /// Full route-resource release; no tool cancellation or session retirement is implied.
    /// Callers must separately join their run/tool users before releasing their resources.
    func close() async {
        precondition(!isLeaseManaged, "Dispose a leased route through its lease owner")
        await closePhysicalResources()
    }

    private func closePhysicalResources() async {
        isClosing = true
        ownerLifetime = nil
        await catalogTransitionTail?.value
        if let handle = catalogHandle {
            await unregisterCatalog(handle)
        }
        await closePhysicalDomainRoute()
        // A prematurely closed route must retain its original context cleanup operations until
        // their mappings have been consumed; never resolve a reopened catalog for that obligation.
        releaseContextOwnerIfUnregisteredAndDrained()
    }

    func releaseContextOwnerIfUnregisteredAndDrained() {
        guard runRouteBindings.connectionIDToRunID.snapshot.isEmpty,
              !runRouteBindings.hasRetainedCleanupOwnership else { return }
        contextCleanupOwner = nil
        if catalogHandle == nil {
            catalog = nil
            runRouting = nil
        }
    }

    /// Retain the observed registration even if close has just begun: teardown must retract an
    /// in-flight producer's exact effect. This receipt is cleanup ownership, not fresh admission.
    func retainConnection(_ registration: DomainConnectionRegistration) {
        replaceConnection(registration.connectionID, with: RetainedConnection(registration: registration, policyID: nil))
    }

    /// Transport disconnect may arrive through a different legacy server than the provider that
    /// observed this connection. Resolve that disconnect once; owner teardown never uses this path.
    func releaseDisconnectedConnection(_ connectionID: UUID) async {
        guard let coordinator else { return }
        let snapshot = await coordinator.snapshot()
        guard let registration = snapshot.connections.first(where: { $0.registration.connectionID == connectionID })?.registration else { return }
        if connections[connectionID]?.registration == registration {
            replaceConnection(connectionID, with: nil)
        }
        await releaseConnection(registration)
    }

    private func releaseConnection(_ registration: DomainConnectionRegistration) async {
        guard let coordinator else { return }
        let released = await coordinator.unregisterConnection(registration, operationID: UUID())
        if released.disposition == .applied || released.disposition == .unchanged {
            await domainRuntime.domainHost.releaseConnection(
                connectionID: registration.connectionID, connectionGeneration: registration.generation
            )
        } else {
            logger.warning("Domain connection release refused connection=\(registration.connectionID) generation=\(registration.generation) disposition=\(String(describing: released.disposition))")
        }
    }

    /// Legacy window teardown closes domain admission before draining runs. Keep the mapping owner
    /// alive through that drain, just as the server-owned lifetime was before resource extraction.
    func closeDomainAdmission() {
        precondition(!isLeaseManaged, "Dispose a leased route through its lease owner")
        isClosing = true
    }

    /// The caller first closes and joins its publication producers. Already-installed connection
    /// generations are withdrawn through the canonical coordinator, never by a guessed successor.
    func closeDomainRoute() async {
        precondition(!isLeaseManaged, "Dispose a leased route through its lease owner")
        await closePhysicalDomainRoute()
    }

    private func closePhysicalDomainRoute() async {
        isClosing = true
        if let closeTask { await closeTask.value
            return
        }
        let task = Task { @MainActor in
            await self.routingPublicationTail?.value
            self.routingPublicationTail = nil
            self.registrationTask?.cancel()
            if self.descriptor == nil, let registration = self.registrationTask {
                self.descriptor = await registration.value
            }
            self.registrationTask = nil
            defer { AppDomainRuntimeComposition.shared.forgetRouteResources(self, in: self.domainRuntime) }
            guard let coordinator = self.coordinator else { return }
            for connectionID in Array(self.connections.keys) {
                guard let registration = self.replaceConnection(connectionID, with: nil) else { continue }
                await self.releaseConnection(registration.registration)
            }
            guard let descriptor = self.descriptor else { return }
            _ = await coordinator.unregisterWindow(
                windowID: descriptor.windowID, generation: descriptor.generation, operationID: UUID()
            )
            self.descriptor = nil
        }
        closeTask = task
        await task.value
        closeTask = nil
    }

    /// Physical route lifetime, separate from workspace epochs and from run admission.
    @MainActor
    final class LeaseOwner {
        enum Role { case presentation, execution }

        @MainActor
        final class Lease {
            private let owner: LeaseOwner
            private let id: UUID
            let role: Role
            private var claimedByExecutionHost = false

            func transferToExecutionHost(on route: MCPHostRouteResources) -> (@MainActor () async -> Void)? {
                guard role == .execution, owner.route === route, !owner.disposalRequested,
                      owner.leases.contains(id), !claimedByExecutionHost else { return nil }
                claimedByExecutionHost = true
                return { [owner, id] in await owner.release(id) }
            }

            fileprivate init(owner: LeaseOwner, id: UUID, role: Role) {
                self.owner = owner
                self.id = id
                self.role = role
            }

            /// Release only after this user has drained. Dropping a reference is not a drain receipt.
            func release() async {
                guard !claimedByExecutionHost else { return }
                await owner.release(id)
            }
        }

        let route: MCPHostRouteResources
        private var leases: Set<UUID> = []
        private var disposalRequested = false
        private var disposalTask: Task<Void, Never>?

        init(identity: MCPHostRouteIdentity, coordinator: DomainRoutingCoordinator?, runtime: MCPDomainRuntime) {
            route = MCPHostRouteResources(identity: identity, coordinator: coordinator, runtime: runtime, isLeaseManaged: true)
        }

        func acquire(_ role: Role) -> Lease? {
            guard !disposalRequested else { return nil }
            let id = UUID()
            leases.insert(id)
            return Lease(owner: self, id: id, role: role)
        }

        /// Stops issuing leases. Does not wait for outstanding owners (the caller may hold one).
        func requestTerminalDisposal() async {
            disposalRequested = true
            await finishDisposalIfUnleased()
        }

        private func release(_ id: UUID) async {
            leases.remove(id)
            await finishDisposalIfUnleased()
        }

        private func finishDisposalIfUnleased() async {
            guard disposalRequested, leases.isEmpty else { return }
            if let disposalTask {
                await disposalTask.value
                return
            }
            route.isClosing = true
            let task = Task { [route] in await route.closePhysicalResources() }
            disposalTask = task
            await task.value
        }
    }
}
