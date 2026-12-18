import RepoPromptMCPServer
import RepoPromptSettingsCore

// MARK: - Connection Management Components

import Combine
import CryptoKit
import Darwin
import Dispatch
import Foundation

struct MCPConnectionExecutionRoutingSnapshot {
    let purpose: MCPRunPurpose
    let selectedWindowID: Int?
    let cachedRunID: UUID?
}

import Logging
import MCP
import Ontology
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptWorkspaceContext
import SwiftUI

/// A single bootstrap invocation's revocable commit fence, never a grant or provisional activation.
/// The network owner qualifies/arms it and revokes it before authority writes. Only the final,
/// synchronous MainActor incarnation CAS may run under its per-request lock; no async settlement.
final class MCPBecomeOverseerActivationProof: @unchecked Sendable {
    let routeToken: AgentSessionLinkRunCatalogRouteToken
    private let invocationID: UUID
    private let connectionIdentity: ObjectIdentifier
    private let windowIdentity: MCPWindowToolDispatchIdentity
    private let lock = NSLock()
    private var valid = true
    private var armed = false
    private var independentRegistration: MCPRunRoutingCleanupReceipt?
    /// Installed synchronously on MainActor before network qualification starts. Sinks only revoke.
    private var familyObservers: [AnyCancellable] = []

    private init(
        invocationID: UUID,
        routeToken: AgentSessionLinkRunCatalogRouteToken,
        authorization: MCPToolDispatchAuthorization,
        windowIdentity: MCPWindowToolDispatchIdentity
    ) {
        self.invocationID = invocationID
        self.routeToken = routeToken
        connectionIdentity = authorization.connectionIdentity
        self.windowIdentity = windowIdentity
    }

    /// Captures immutable ingress identity and starts family revocation without any actor hop.
    /// This is not qualification or admission: the network issuer must independently verify it.
    @MainActor
    static func prepareObservingFamily(
        invocation: ToolInvocationContext,
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> MCPBecomeOverseerActivationProof? {
        guard !Task.isCancelled,
              case .network = invocation.origin,
              invocation.toolName == MCPWindowToolName.becomeOverseer,
              invocation.metadata.invocationID == invocation.invocationID,
              let authorization = invocation.dispatchAuthorization,
              invocation.connectionID == authorization.connectionID,
              let windowIdentity = authorization.windowIdentity,
              windowIdentity.windowID == endpoint.windowID,
              invocation.metadata.windowID == endpoint.windowID,
              let token = windowIdentity.modelRouteToken,
              token.observerEndpoint == endpoint,
              token.connectionID == authorization.connectionID,
              token.connectionLifecycleGeneration == authorization.lifecycleGeneration
        else { return nil }
        let proof = MCPBecomeOverseerActivationProof(
            invocationID: invocation.invocationID, routeToken: token,
            authorization: authorization, windowIdentity: windowIdentity
        )
        proof.observeFamilyAvailability()
        return proof
    }

    /// Called only after the issuer's independent current invocation/route checks, before registry
    /// insertion in the same unsuspended network actor segment. An observed proof is never reusable.
    fileprivate func matchesUnarmed(
        invocationID: UUID,
        routeToken: AgentSessionLinkRunCatalogRouteToken,
        authorization: MCPToolDispatchAuthorization,
        windowIdentity: MCPWindowToolDispatchIdentity
    ) -> Bool {
        lock.withLock {
            valid && !armed
                && self.invocationID == invocationID
                && self.routeToken == routeToken
                && connectionIdentity == authorization.connectionIdentity
                && authorization.connectionID == routeToken.connectionID
                && authorization.lifecycleGeneration == routeToken.connectionLifecycleGeneration
                && self.windowIdentity.windowID == windowIdentity.windowID
                && self.windowIdentity.modelRouteToken == windowIdentity.modelRouteToken
                && self.windowIdentity.windowStateIdentity == windowIdentity.windowStateIdentity
                && self.windowIdentity.serverViewModelIdentity == windowIdentity.serverViewModelIdentity
                && self.windowIdentity.catalogRegistrationHandle == windowIdentity.catalogRegistrationHandle
        }
    }

    /// Also used by request cancellation/cleanup. Revocation and commit have one linearization point.
    func invalidate() {
        lock.withLock { valid = false }
    }

    fileprivate func arm(independentRegistration: MCPRunRoutingCleanupReceipt?) -> Bool {
        lock.withLock {
            guard valid, !armed else { return false }
            self.independentRegistration = independentRegistration
            armed = true
            return true
        }
    }

    @MainActor
    fileprivate func observeFamilyAvailability() {
        let store = ToolAvailabilityStore.shared
        let revokeIfDisabled: (Set<String>) -> Void = { [weak self] names in
            if names.contains(MCPWindowToolName.agentSessionLink) || names.contains(MCPWindowToolName.becomeOverseer) {
                self?.invalidate()
            }
        }
        // @Published emits the proposed value synchronously, before assignment. A disable/enable
        // ABA during network qualification or the no-link await therefore revokes before any broadcast.
        familyObservers = [
            store.$disabledTools.sink(receiveValue: revokeIfDisabled),
            store.$globallySuppressedTools.sink(receiveValue: revokeIfDisabled)
        ]
    }

    /// Single use. `commit` must only recheck session-local incarnation/eligibility and perform its
    /// synchronous activation CAS. It must not call back into network authority or mutate policy.
    @MainActor
    func commitIfCurrent(
        invocation: ToolInvocationContext,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        _ commit: () -> Bool
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard valid, armed, !Task.isCancelled,
              case .network = invocation.origin,
              invocation.toolName == MCPWindowToolName.becomeOverseer,
              invocation.invocationID == invocationID,
              invocation.metadata.invocationID == invocationID,
              invocation.connectionID == routeToken.connectionID,
              endpoint == routeToken.observerEndpoint,
              invocation.metadata.windowID == endpoint.windowID,
              let authorization = invocation.dispatchAuthorization,
              authorization.connectionID == routeToken.connectionID,
              authorization.connectionIdentity == connectionIdentity,
              authorization.lifecycleGeneration == routeToken.connectionLifecycleGeneration,
              authorization.windowIdentity?.windowID == endpoint.windowID,
              authorization.windowIdentity?.modelRouteToken == routeToken,
              authorization.windowIdentity?.windowStateIdentity == windowIdentity.windowStateIdentity,
              authorization.windowIdentity?.serverViewModelIdentity == windowIdentity.serverViewModelIdentity,
              authorization.windowIdentity?.catalogRegistrationHandle == windowIdentity.catalogRegistrationHandle,
              ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.agentSessionLink),
              ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.becomeOverseer),
              hasCurrentEndpoint(endpoint)
        else {
            valid = false
            return false
        }
        valid = false
        return commit()
    }

    /// Called under the proof lock on MainActor. Validate the owner captured by admission,
    /// never a replacement host or the window that happened to present the original session.
    @MainActor
    private func hasCurrentEndpoint(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if let registration = independentRegistration {
            guard let owner = registration.routeOwner,
                  ObjectIdentifier(owner) == windowIdentity.windowStateIdentity,
                  ObjectIdentifier(owner) == windowIdentity.serverViewModelIdentity,
                  owner.catalogHandle == windowIdentity.catalogRegistrationHandle else { return false }
            return owner.registeredModelObserverEndpoint(
                registration: registration, connectionID: routeToken.connectionID,
                workspaceID: endpoint.workspaceID, tabID: endpoint.tabID
            ) == endpoint
        }
        guard let window = WindowStatesManager.shared.modelRoutingWindow(withID: endpoint.windowID),
              ObjectIdentifier(window) == windowIdentity.windowStateIdentity,
              ObjectIdentifier(window.mcpServer) == windowIdentity.serverViewModelIdentity,
              window.mcpServer.runRouteBindings.hasCurrentMapping(
                  runID: routeToken.runID, connectionID: routeToken.connectionID, expectedTabID: endpoint.tabID
              ) else { return false }
        return window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint
    }
}

extension ServerNetworkManager {
    /// Revoke before publishing an affected connection/run write. Lifecycle _modify stages its
    /// proposed value until this fence runs; comparing after a backing-state write would be too late.
    /// Revocation is sticky across ABA. Only global lifecycle/enablement writers use the default.
    /// No ordinary catalog path walks this request-only registry; an empty registry is a no-op.
    func revokeBecomeOverseerActivationProofs(
        where isAffected: (AgentSessionLinkRunCatalogRouteToken) -> Bool = { _ in true }
    ) {
        guard !becomeOverseerActivationProofs.isEmpty else { return }
        let proofs = becomeOverseerActivationProofs
        for (invocationID, entry) in proofs {
            guard let proof = entry.value else {
                becomeOverseerActivationProofs.removeValue(forKey: invocationID)
                continue
            }
            if isAffected(proof.routeToken) {
                proof.invalidate()
                becomeOverseerActivationProofs.removeValue(forKey: invocationID)
            }
        }
    }

    /// The same unarmed proof must already observe family withdrawal before this first network check.
    /// Verify its complete ingress identity independently and register without suspension, then sample
    /// current authority before arming. No activation is published here or during async qualification.
    func issueBecomeOverseerActivationProof(
        invocation: ToolInvocationContext,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        observedProof proof: MCPBecomeOverseerActivationProof
    ) async -> MCPBecomeOverseerActivationProof? {
        var issued = false
        defer {
            if !issued {
                proof.invalidate()
                if becomeOverseerActivationProofs[invocation.invocationID]?.value === proof {
                    becomeOverseerActivationProofs.removeValue(forKey: invocation.invocationID)
                }
            }
        }
        guard !Task.isCancelled, isEnabledState,
              case .network = invocation.origin,
              invocation.toolName == MCPWindowToolName.becomeOverseer,
              invocation.metadata.invocationID == invocation.invocationID,
              let authorization = invocation.dispatchAuthorization,
              invocation.connectionID == authorization.connectionID,
              isCurrentToolDispatchAuthorization(authorization),
              let windowIdentity = authorization.windowIdentity,
              windowIdentity.windowID == endpoint.windowID,
              invocation.metadata.windowID == endpoint.windowID,
              let route = cachedModelRunRoute(connectionID: authorization.connectionID),
              route.windowID == endpoint.windowID, route.tabID == endpoint.tabID,
              route.connectionLifecycleGeneration == authorization.lifecycleGeneration
        else { return nil }
        becomeOverseerActivationProofs = becomeOverseerActivationProofs.filter { $0.value.value != nil }
        guard becomeOverseerActivationProofs[invocation.invocationID]?.value == nil else { return nil }
        let token = AgentSessionLinkRunCatalogRouteToken(
            runID: route.runID, observerEndpoint: endpoint, connectionID: authorization.connectionID,
            routingAuthorityGeneration: route.routingAuthorityGeneration,
            connectionLifecycleGeneration: route.connectionLifecycleGeneration
        )
        guard windowIdentity.modelRouteToken == token,
              proof.matchesUnarmed(
                  invocationID: invocation.invocationID, routeToken: token,
                  authorization: authorization, windowIdentity: windowIdentity
              )
        else { return nil }
        let registration = runPolicyStateByRunID[route.runID]?.cleanupReceipt
        let independentRegistration = registration?.routeOwner?.identity.kind == .independent ? registration : nil
        becomeOverseerActivationProofs[invocation.invocationID] = .init(value: proof)
        #if DEBUG
            await debugAfterBecomeOverseerProofRegistrationForTesting?(invocation.invocationID, endpoint)
        #endif
        let snapshot = await MCPInvocationContextBridge.withInvocation(invocation) {
            await liveSessionLinkGrantSnapshot(connectionID: authorization.connectionID, modelOnly: true)
        }
        guard !Task.isCancelled, isEnabledState,
              snapshot?.routeToken == token, snapshot?.canBecomeOverseer == true,
              isCurrentToolDispatchAuthorization(authorization),
              isCurrentCatalogRouteToken(token),
              effectivePolicyState(for: authorization.connectionID).taskLabelKind != .explore,
              independentRegistration.map(ownsRunRegistration) ?? true,
              proof.arm(independentRegistration: independentRegistration)
        else { return nil }
        issued = true
        return proof
    }

    func resolvedRouteToolSupport(forConnection connectionID: UUID, windowID: Int?) async -> MCPRouteToolSupport {
        let runState = runIDByConnectionID[connectionID].flatMap { runPolicyStateByRunID[$0] }
        let effectiveWindowID: Int?
        if let runWindowID = runState?.windowID {
            if let windowID, windowID != runWindowID { return .none }
            effectiveWindowID = runWindowID
        } else {
            effectiveWindowID = windowID
        }
        guard let effectiveWindowID else { return .unrestricted }
        let host = domainHost
        let origin = runState?.cleanupReceipt?.routeOwner
        let runtime = AppDomainRuntimeComposition.shared.runtime
        if runtime.toolRegistry === host.registry {
            switch await AppDomainRuntimeComposition.shared.independentRouteResources(routeID: effectiveWindowID, in: runtime) {
            case .unavailable: return .none
            case let .available(owner):
                guard origin == nil || origin === owner else { return .none }
                return await owner.activeRouteToolSupport(connectionID: connectionID, discovery: (runState?.purpose ?? runPurposeByConnection[connectionID]) == .discoverRun, receipt: runState?.cleanupReceipt)
            case .unregistered:
                if origin?.identity.kind == .independent { return .none }
            }
        }
        return await host.registry.routeToolSupport(for: .window(id: effectiveWindowID)) ?? .none
    }

    /// Uses the same immutable domain advertisement and client shaping as tools/list. No route
    /// discovery, persistence, provider lookup, or session census is performed here.
    func expectedSessionLinkCatalogSurface(
        connectionID: UUID,
        snapshot: LiveSessionLinkGrantSnapshot?
    ) async -> Data? {
        guard let snapshot, let windowID = runPolicyStateByRunID[snapshot.routeToken.runID]?.windowID else { return nil }
        let policy = effectivePolicyState(for: connectionID)
        let disabled = ToolAvailabilityStore.sharedEffectiveDisabledToolsSnapshot()
        let domainPolicy = MCPToolAdmissionPolicy.clientPolicySnapshot(
            restricted: policy.restricted,
            additional: policy.additional.union(snapshot.additionalGrants),
            taskLabelKind: policy.taskLabelKind,
            allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools,
            hasExactAgentSessionLinkGrant: snapshot.hasAnyActiveLink,
            canBecomeOverseer: snapshot.canListBecomeOverseer,
            hasActivatedOverseer: snapshot.hasActivatedOverseer
        )
        let routeSupport = await resolvedRouteToolSupport(forConnection: connectionID, windowID: windowID)
        let catalog = await domainHost.advertisedCatalog(.init(
            isGloballyEnabled: isEnabledState,
            disabledToolNames: disabled,
            policy: domainPolicy,
            agentSessionLinkSurface: snapshot.toolSurface, routeToolSupport: routeSupport,
            hasActiveAgentRoute: isCurrentCatalogRouteToken(snapshot.routeToken)
        ))
        var tools: [MCP.Tool] = []
        for definition in catalog.definitions where AgentSessionLinkCatalogSurface.toolNames.contains(definition.name) {
            guard let schema = try? await cachedSchema(
                for: definition.name, schema: definition.inputSchema,
                purpose: policy.purpose, agentSessionLinkSurface: snapshot.toolSurface, routeToolSupport: routeSupport
            ) else { return nil }
            tools.append(.init(
                name: definition.name,
                description: advertisedToolDescription(for: definition.name, baseDescription: definition.description, purpose: policy.purpose),
                inputSchema: schema,
                annotations: CodexMCPToolAnnotationProjection.project(definition.annotations.mcpAnnotations, clientIdentifier: clientIdentifier(forConnection: connectionID))
            ))
        }
        return try? AgentSessionLinkCatalogSurface.fingerprint(tools)
    }

    func currentOrInitializeRunCatalogCausalWatermark(for runID: UUID) -> UInt64 {
        if let watermark = runCatalogCausalWatermarkByRunID[runID] { return watermark }
        nextRunCatalogCausalWatermark += 1
        runCatalogCausalWatermarkByRunID[runID] = nextRunCatalogCausalWatermark
        return nextRunCatalogCausalWatermark
    }

    func advanceRunCatalogCausalWatermark(for runID: UUID, onlyIfTracked: Bool = true) {
        guard !onlyIfTracked || runCatalogCausalWatermarkByRunID[runID] != nil else { return }
        nextRunCatalogCausalWatermark += 1
        runCatalogCausalWatermarkByRunID[runID] = nextRunCatalogCausalWatermark
    }

    func runCatalogSocketIncarnation(for connectionID: UUID) -> RunCatalogSocketIncarnation? {
        guard !connectionsBeingRemoved.contains(connectionID), let connection = connections[connectionID],
              let generation = connectionLifecycleGenerationByID[connectionID], isCurrentLifecycle(generation)
        else { return nil }
        return .init(connectionID: connectionID, connectionIdentity: ObjectIdentifier(connection), lifecycleGeneration: generation)
    }

    func runCatalogSocketIsCurrent(_ incarnation: RunCatalogSocketIncarnation) -> Bool {
        runCatalogSocketIncarnation(for: incarnation.connectionID) == incarnation
    }

    struct RetainedReadyCatalog {
        let projection: AgentSessionLinkRunCatalogProjection
        let watermark: UInt64?
        let advertisementRevision: UInt64
    }

    struct RunCatalogListCompletion {
        let needsRelist: Bool
        var commitList: ((isolated ServerNetworkManager) -> AgentSessionLinkRunCatalogProjection?)?
        var requiresRetry = false
        var retainedReadyCatalog: RetainedReadyCatalog?
    }

    @discardableResult
    func completeRunCatalogObservation(
        connectionID: UUID,
        incarnation capturedIncarnation: RunCatalogSocketIncarnation? = nil,
        initialRouteToken: AgentSessionLinkRunCatalogRouteToken?,
        returnedSessionLinkPresence: Bool,
        returnedSurface: Data? = nil,
        returnedCatalog: [String: [MCP.Tool]]? = nil,
        offerInputs: MCPRunCatalogOfferInputs? = nil,
        offerExpiresAt: Date? = nil,
        catalogStartWatermark: UInt64? = nil,
        catalogStartProjectionRevision: UInt64? = nil
    ) async -> RunCatalogListCompletion {
        guard let incarnation = capturedIncarnation ?? runCatalogSocketIncarnation(for: connectionID),
              runCatalogSocketIsCurrent(incarnation) else { return .init(needsRelist: false) }
        let runID = initialRouteToken?.runID ?? runIDByConnectionID[connectionID]
        let synthetic = capturedIncarnation == nil
        let actualSelfNoop = returnedCatalog?[MCPWindowToolName.selfNoop]
        let completionWatermark = catalogStartWatermark
        guard let runID, runIDByConnectionID[connectionID] == runID,
              synthetic || initialRouteToken?.runID == runID
        else {
            return .init(needsRelist: false, requiresRetry: !synthetic && initialRouteToken != nil)
        }

        let initialRevision = runCatalogObservationByRunID[runID]?.projectionRevision ?? 0
        // Advertisement crossed other owners above. This fresh read is intentional: reusing its
        // initial role sample could qualify a catalog after revocation, rebind or activation change.
        let finalSnapshot = await liveSessionLinkGrantSnapshot(connectionID: connectionID)
        let currentOfferInputs: MCPRunCatalogOfferInputs? = if let route = finalSnapshot?.routeToken {
            await runCatalogOfferInputs(route: route)
        } else {
            nil
        }
        let computedSurface = await expectedSessionLinkCatalogSurface(connectionID: connectionID, snapshot: finalSnapshot)
        #if DEBUG
            await debugAfterExpectedCatalogSurfaceForTesting?()
        #endif
        guard runCatalogSocketIsCurrent(incarnation) else { return .init(needsRelist: false) }
        guard runIDByConnectionID[connectionID] == runID else {
            return .init(needsRelist: false, requiresRetry: !synthetic)
        }
        /// Defer actual-list publication to the successful response boundary. The same
        /// run-local fences apply whether the response carries definitions or just fingerprints.
        func stageList(
            route: AgentSessionLinkRunCatalogRouteToken, needsRelist: Bool,
            publish: @escaping (isolated ServerNetworkManager) -> AgentSessionLinkRunCatalogProjection?
        ) -> RunCatalogListCompletion {
            let watermark = runCatalogCausalWatermarkByRunID[runID]
            let advertisement = Self.catalogAdvertisementRevision
            let enabled = isEnabledState
            return .init(needsRelist: needsRelist, commitList: { manager in
                guard manager.runCatalogSocketIsCurrent(incarnation), manager.runIDByConnectionID[connectionID] == runID,
                      manager.isCurrentCatalogRouteToken(route), manager.isEnabledState == enabled,
                      manager.runCatalogCausalWatermarkByRunID[runID] == watermark,
                      manager.pendingPolicyApplicationIDByRunID[runID] == nil,
                      manager.pendingPolicyApplicationIDByConnectionID[connectionID] == nil,
                      Self.catalogAdvertisementRevision == advertisement else { return nil }
                return publish(manager)
            })
        }
        let currentObservation = runCatalogObservationByRunID[runID]
        let hasNewerObservation = (currentObservation?.projectionRevision ?? 0) > initialRevision
        let routeTokensAgree = finalSnapshot?.routeToken == initialRouteToken
        // Expected-definition computation crosses actors. Preserve a newer same-route expectation
        // and its membership facts while merging this list's actual returned evidence. Shaping can
        // change without a role snapshot change (for example, disabling MCP or the tool family).
        // A newer unknown/successor route must not be overwritten by this old completion either.
        let routeIsCurrent = routeTokensAgree && isCurrentCatalogRouteToken(finalSnapshot?.routeToken)
            && (!hasNewerObservation || currentObservation?.routeToken == finalSnapshot?.routeToken)
        // A list that began before a newer publication cannot supply positive tool evidence.
        // Causal qualification is local to the run, independently of delivery ordering.
        let catalogIsCurrent = completionWatermark.map {
            runCatalogCausalWatermarkByRunID[runID] == $0
        } ?? synthetic
        let currentRouteToken = currentObservation?.routeToken
        // A late list records what the client received, but cannot restore
        // cached definitions invalidated by a newer publication on the same route.
        let mergesLateSurface = !synthetic && routeIsCurrent && !catalogIsCurrent
            && currentRouteToken == initialRouteToken && returnedSurface != nil
            && pendingPolicyApplicationIDByRunID[runID] == nil && pendingPolicyApplicationIDByConnectionID[connectionID] == nil
            && catalogStartProjectionRevision.map { (currentObservation?.projectionRevision ?? 0) > $0 } == true
        let preservesNewerExpectation = hasNewerObservation || mergesLateSurface
        let expectedSurface = preservesNewerExpectation ? currentObservation?.expectedSurface : computedSurface
        let liveAnyLinkPresence = preservesNewerExpectation ? currentObservation?.hasAnyActiveLink : finalSnapshot?.hasAnyActiveLink
        let liveOutboundPresence = preservesNewerExpectation ? currentObservation?.hasActiveOutboundLink : finalSnapshot?.hasActiveOutboundLink
        let liveCatalogPresence = liveAnyLinkPresence == true || finalSnapshot?.hasActivatedOverseer == true
        let membershipAgrees = returnedSurface.map { $0 == expectedSurface }
            ?? (liveCatalogPresence == returnedSessionLinkPresence)
        // The currently authoritative successor may replace a preserved unready predecessor.
        // A late predecessor completion still fails `routeIsCurrent` and cannot overwrite a
        // successor observation it does not own.
        let ownsObservation = routeIsCurrent || (initialRouteToken != nil && currentRouteToken == initialRouteToken)
        let offerIsCurrent = !synthetic && routeIsCurrent && catalogIsCurrent && isEnabledState
            && pendingPolicyApplicationIDByRunID[runID] == nil && pendingPolicyApplicationIDByConnectionID[connectionID] == nil
            && offerInputs != nil && offerInputs == currentOfferInputs
            && offerInputs?.advertisementRevision == Self.catalogAdvertisementRevision
            && (offerExpiresAt.map { Date() < $0 } ?? true)
        let observedSelfNoop = currentObservation?.returnedCatalog?[MCPWindowToolName.selfNoop]
        let contradictsObservedSelfNoop = !offerIsCurrent && observedSelfNoop != nil && observedSelfNoop != actualSelfNoop
        if !synthetic, !mergesLateSurface, let observation = currentObservation, currentRouteToken == initialRouteToken,
           routeIsCurrent, let initialRouteToken, contradictsObservedSelfNoop
        {
            return stageList(route: initialRouteToken, needsRelist: isEnabledState) { manager in
                manager.prepareRunCatalogObservation(
                    runID: runID, routeToken: initialRouteToken,
                    hasAgentSessionLink: nil,
                    hasAnyActiveLink: observation.hasAnyActiveLink, hasActiveOutboundLink: observation.hasActiveOutboundLink,
                    origin: .invalidation
                )
            }
        }
        if ownsObservation, catalogIsCurrent || mergesLateSurface {
            if !synthetic, routeIsCurrent, let route = finalSnapshot?.routeToken {
                let qualifiedInputs = offerIsCurrent ? offerInputs : nil
                let needsRelist = !membershipAgrees || (mergesLateSurface && isEnabledState && contradictsObservedSelfNoop)
                return stageList(route: route, needsRelist: needsRelist) { manager in
                    if let qualifiedInputs {
                        guard qualifiedInputs.advertisementRevision == Self.catalogAdvertisementRevision,
                              offerExpiresAt.map({ Date() < $0 }) ?? true else { return nil }
                    }
                    return manager.prepareRunCatalogObservation(
                        runID: runID, routeToken: route,
                        hasAgentSessionLink: membershipAgrees ? returnedSessionLinkPresence : nil,
                        hasAnyActiveLink: liveAnyLinkPresence, hasActiveOutboundLink: liveOutboundPresence,
                        expectedSurface: expectedSurface, returnedSurface: returnedSurface,
                        returnedCatalog: membershipAgrees && qualifiedInputs != nil ? returnedCatalog : nil,
                        offerInputs: membershipAgrees ? qualifiedInputs : nil,
                        offerExpiresAt: membershipAgrees && qualifiedInputs != nil ? offerExpiresAt : nil,
                        origin: membershipAgrees ? .completeList : .invalidation
                    )
                }
            }
            guard synthetic else { return .init(needsRelist: false, requiresRetry: initialRouteToken != nil) }
            _ = await publishRunCatalogObservation(
                runID: runID,
                routeToken: routeIsCurrent ? finalSnapshot?.routeToken : currentRouteToken,
                hasAgentSessionLink: routeIsCurrent && (membershipAgrees || synthetic) ? returnedSessionLinkPresence : nil,
                hasAnyActiveLink: routeIsCurrent ? liveAnyLinkPresence : nil,
                hasActiveOutboundLink: routeIsCurrent ? liveOutboundPresence : nil,
                expectedSurface: routeIsCurrent ? expectedSurface : nil,
                returnedSurface: routeIsCurrent ? returnedSurface : nil,
                supersedesWaiters: false,
                origin: .syntheticDebug
            )
        } else if !synthetic, routeIsCurrent, !membershipAgrees, let actual = returnedSurface,
                  let initialRouteToken, runCatalogSocketIsCurrent(incarnation)
        {
            let repairWatermark = runCatalogCausalWatermarkByRunID[runID]
            let repairPolicy = runPolicyStateByRunID[runID]?.admissionRevision
            let repairAdvertisement = Self.catalogAdvertisementRevision
            let repairEnabled = isEnabledState
            let freshSnapshot = await liveSessionLinkGrantSnapshot(connectionID: connectionID)
            let freshExpected = await expectedSessionLinkCatalogSurface(connectionID: connectionID, snapshot: freshSnapshot)
            if let freshExpected, freshExpected != actual, freshSnapshot?.routeToken == initialRouteToken,
               runCatalogSocketIsCurrent(incarnation), runIDByConnectionID[connectionID] == runID,
               isCurrentCatalogRouteToken(initialRouteToken), runCatalogCausalWatermarkByRunID[runID] == repairWatermark,
               runPolicyStateByRunID[runID]?.admissionRevision == repairPolicy,
               Self.catalogAdvertisementRevision == repairAdvertisement, isEnabledState == repairEnabled,
               pendingPolicyApplicationIDByRunID[runID] == nil, pendingPolicyApplicationIDByConnectionID[connectionID] == nil
            {
                return stageList(route: initialRouteToken, needsRelist: true) { manager in
                    manager.prepareRunCatalogObservation(
                        runID: runID, routeToken: initialRouteToken, hasAgentSessionLink: nil,
                        hasAnyActiveLink: freshSnapshot?.hasAnyActiveLink, hasActiveOutboundLink: freshSnapshot?.hasActiveOutboundLink,
                        expectedSurface: freshExpected, returnedSurface: actual, origin: .invalidation
                    )
                }
            }
        }

        // Without its own commit, a run-backed response may only succeed if a
        // matching current observation already proves readiness.
        let requiresObservation = !synthetic && initialRouteToken != nil
        let retainedReadyCatalog: RetainedReadyCatalog? = if requiresObservation, routeIsCurrent,
                                                             let observation = currentObservation, observation.origin == .completeList,
                                                             observation.routeToken == initialRouteToken, observation.returnedSurface == returnedSurface,
                                                             observation.projection.isReady
        {
            .init(
                projection: observation.projection,
                watermark: runCatalogCausalWatermarkByRunID[runID],
                advertisementRevision: Self.catalogAdvertisementRevision
            )
        } else { nil }
        return .init(
            needsRelist: routeIsCurrent && (!membershipAgrees || (mergesLateSurface && isEnabledState && contradictsObservedSelfNoop))
                && runCatalogSocketIsCurrent(incarnation) && isCurrentCatalogRouteToken(initialRouteToken),
            requiresRetry: requiresObservation && retainedReadyCatalog == nil,
            retainedReadyCatalog: retainedReadyCatalog
        )
    }

    /// Reads only the existing run observation; never waits for catalog convergence or requests a
    /// relist. Callers still own routine-role, exact attempt and final binding qualification.
    func hasCurrentReturnedTool(
        _ definition: MCP.Tool,
        routeToken: AgentSessionLinkRunCatalogRouteToken,
        projectionRevision: UInt64
    ) async -> Bool {
        guard let currentRoute = await authoritativeRunCatalogRouteToken(for: routeToken.runID),
              currentRoute.hasSameClientIncarnation(as: routeToken) else { return false }
        let enabled = ToolAvailabilityStore.isSharedToolEnabledSnapshot(definition.name)
        let inputs = await runCatalogOfferInputs(route: currentRoute)
        guard enabled, isEnabledState, isCurrentCatalogRouteToken(currentRoute),
              let observation = runCatalogObservationByRunID[routeToken.runID],
              observation.origin == .completeList,
              case let projection = observation.projection,
              projection.projectionRevision == projectionRevision,
              projection.routeToken == routeToken,
              let inputs, let offered = projection.offerInputs,
              inputs.advertisementRevision == Self.catalogAdvertisementRevision,
              projection.hasUnchangedOffer, projection.containsReturnedTool(definition)
        else { return false }
        guard definition.name == MCPWindowToolName.selfNoop else { return offered == inputs }

        // A persistent client may keep a direct self_noop offer across unrelated catalog churn.
        // Reprove only its original definition against live policy, without treating the old list as current.
        guard offered.matchesExceptRegistryAndLinks(inputs),
              let current = await liveSelfNoopDefinition(route: currentRoute), current.tool == definition,
              await runCatalogOfferInputs(route: currentRoute) == inputs,
              isEnabledState, isCurrentCatalogRouteToken(currentRoute),
              inputs.advertisementRevision == Self.catalogAdvertisementRevision,
              runCatalogObservationByRunID[routeToken.runID]?.projectionRevision == projection.projectionRevision
        else { return false }
        let now = Date()
        return projection.hasUnchangedOffer(at: now) && (current.expiresAt.map { now < $0 } ?? true)
    }

    private func liveSelfNoopDefinition(route: AgentSessionLinkRunCatalogRouteToken) async -> (tool: MCP.Tool, expiresAt: Date?)? {
        let connectionID = route.connectionID
        let linkExpiry = await AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority.catalogConsentExpiresAt(endpoint: route.observerEndpoint)
        let scopeExpiry = await Self.runCatalogScopeOfferExpiry(grantedTo: route.observerEndpoint.sessionID)
        let expiresAt = [scopeExpiry, linkExpiry].compactMap(\.self).min()
        guard expiresAt.map({ Date() < $0 }) ?? true,
              let grants = await liveSessionLinkGrantSnapshot(connectionID: connectionID),
              grants.routeToken == route, grants.hasActiveOutboundLink else { return nil }
        let policy = effectivePolicyState(for: connectionID)
        let disabled = ToolAvailabilityStore.sharedEffectiveDisabledToolsSnapshot()
        let domainPolicy = MCPToolAdmissionPolicy.clientPolicySnapshot(
            restricted: policy.restricted, additional: policy.additional.union(grants.additionalGrants),
            taskLabelKind: policy.taskLabelKind, allowsAgentExternalControlTools: policy.allowsAgentExternalControlTools,
            hasExactAgentSessionLinkGrant: grants.hasAnyActiveLink,
            canBecomeOverseer: grants.canListBecomeOverseer, hasActivatedOverseer: grants.hasActivatedOverseer
        )
        let routeSupport = await resolvedRouteToolSupport(forConnection: connectionID, windowID: presentationWindowByConnection[connectionID] ?? route.observerEndpoint.windowID)
        guard let current = await domainHost.advertisedTool(
            named: MCPWindowToolName.selfNoop, scope: .window(id: route.observerEndpoint.windowID),
            request: .init(
                isGloballyEnabled: isEnabledState,
                disabledToolNames: disabled,
                policy: domainPolicy,
                agentSessionLinkSurface: grants.toolSurface, routeToolSupport: routeSupport,
                hasActiveAgentRoute: isCurrentCatalogRouteToken(route)
            )
        ) else { return nil }
        guard expiresAt.map({ Date() < $0 }) ?? true else { return nil }
        let tool = MCP.Tool(
            name: current.name,
            description: advertisedToolDescription(for: current.name, baseDescription: current.description, purpose: policy.purpose),
            inputSchema: Self.projectedToolSchema(current.inputSchema, toolName: current.name, purpose: policy.purpose),
            annotations: CodexMCPToolAnnotationProjection.project(current.annotations.mcpAnnotations, clientIdentifier: clientIdentifier(forConnection: connectionID))
        )
        return (tool, expiresAt)
    }

    /// Two bounded revision collections establish a coherent sample across the input owners.
    /// No retry, convergence wait, catalog scan, or inventory scan on send. A mutation after the
    /// shared sample point linearizes after this proof, not as an atomic cross-actor send.
    func runCatalogOfferInputs(route: AgentSessionLinkRunCatalogRouteToken) async -> MCPRunCatalogOfferInputs? {
        guard let first = await collectRunCatalogOfferInputs(route: route),
              let second = await collectRunCatalogOfferInputs(route: route), first == second else { return nil }
        return second
    }

    private func collectRunCatalogOfferInputs(route: AgentSessionLinkRunCatalogRouteToken) async -> MCPRunCatalogOfferInputs? {
        let revision = Self.catalogAdvertisementRevision
        let registry = domainHost.registry
        let scope = MCPDomainToolRegistrationScope.window(id: route.observerEndpoint.windowID)
        let registryRevision = await registry.scopePresence(requiredToolNames: [], scope: scope).revision
        let selfNoopRegistration = await registry.resolve(toolName: MCPWindowToolName.selfNoop, scope: scope)?.handle
        let authority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
        let outbound = await authority.observerLinkSetRevision(route.observerEndpoint.sessionID)
        let inbound = await authority.targetLinkSetRevision(route.observerEndpoint.sessionID)
        guard revision == Self.catalogAdvertisementRevision, isCurrentCatalogRouteToken(route) else { return nil }
        return MCPRunCatalogOfferInputs(
            advertisementRevision: revision, registryID: registry.registryID, registryRevision: registryRevision,
            selfNoopRegistration: selfNoopRegistration, outboundRevision: outbound, inboundRevision: inbound,
            policyRevision: runPolicyStateByRunID[route.runID]?.admissionRevision,
            connectionPolicyRevision: policyGenerationByConnectionID[route.connectionID] ?? 0,
            connectionIdentity: connections[route.connectionID].map { ObjectIdentifier($0) },
            clientIdentifier: clientIdentifier(forConnection: route.connectionID)
        )
    }

    /// Final actor-local generation fence after expected-definition actor hops.
    func isCurrentCatalogRouteToken(_ token: AgentSessionLinkRunCatalogRouteToken?) -> Bool {
        guard let token,
              let route = authoritativeRunRouteActorSnapshot(
                  runID: token.runID,
                  connectionID: token.connectionID,
                  windowID: token.observerEndpoint.windowID,
                  tabID: token.observerEndpoint.tabID
              ),
              route.connectionLifecycleGeneration == token.connectionLifecycleGeneration,
              runRoutingAuthorityGenerationByRunID[token.runID] == token.routingAuthorityGeneration
        else { return false }
        return true
    }

    func authoritativeRunCatalogRouteToken(
        for runID: UUID
    ) async -> AgentSessionLinkRunCatalogRouteToken? {
        guard let runState = runPolicyStateByRunID[runID],
              let tabID = runState.tabID
        else { return nil }
        return await authoritativeRunCatalogRouteToken(
            runID: runID,
            windowID: runState.windowID,
            tabID: tabID
        )
    }

    @discardableResult
    func publishRunCatalogObservation(
        runID: UUID,
        routeToken: AgentSessionLinkRunCatalogRouteToken?,
        hasAgentSessionLink: Bool?,
        hasAnyActiveLink: Bool?,
        hasActiveOutboundLink: Bool?,
        expectedSurface: Data? = nil,
        returnedSurface: Data? = nil,
        returnedCatalog: [String: [MCP.Tool]]? = nil,
        offerInputs: MCPRunCatalogOfferInputs? = nil,
        offerExpiresAt: Date? = nil,
        supersedesWaiters: Bool,
        origin: RunCatalogObservationOrigin = .invalidation
    ) async -> AgentSessionLinkRunCatalogProjection {
        let projection = prepareRunCatalogObservation(
            runID: runID,
            routeToken: routeToken,
            hasAgentSessionLink: hasAgentSessionLink,
            hasAnyActiveLink: hasAnyActiveLink,
            hasActiveOutboundLink: hasActiveOutboundLink,
            expectedSurface: expectedSurface,
            returnedSurface: returnedSurface,
            returnedCatalog: returnedCatalog,
            offerInputs: offerInputs,
            offerExpiresAt: offerExpiresAt,
            supersedesWaiters: supersedesWaiters,
            origin: origin
        )
        await deliverRunCatalogObservation(projection, supersedesWaiters: supersedesWaiters)
        return projection
    }

    func prepareRunCatalogObservation(
        runID: UUID,
        routeToken: AgentSessionLinkRunCatalogRouteToken?,
        hasAgentSessionLink: Bool?,
        hasAnyActiveLink: Bool? = nil,
        hasActiveOutboundLink: Bool? = nil,
        expectedSurface: Data? = nil,
        returnedSurface: Data? = nil,
        returnedCatalog: [String: [MCP.Tool]]? = nil,
        offerInputs: MCPRunCatalogOfferInputs? = nil,
        offerExpiresAt: Date? = nil,
        supersedesWaiters: Bool = false,
        origin: RunCatalogObservationOrigin = .invalidation
    ) -> AgentSessionLinkRunCatalogProjection {
        advanceRunCatalogCausalWatermark(for: runID)
        runCatalogProjectionRevision &+= 1
        let observation = RunCatalogObservation(
            origin: origin,
            runID: runID,
            observerEndpoint: routeToken?.observerEndpoint,
            connectionID: routeToken?.connectionID,
            routingAuthorityGeneration: routeToken?.routingAuthorityGeneration,
            connectionLifecycleGeneration: routeToken?.connectionLifecycleGeneration,
            hasAgentSessionLink: hasAgentSessionLink,
            hasAnyActiveLink: hasAnyActiveLink,
            hasActiveOutboundLink: hasActiveOutboundLink,
            expectedSurface: expectedSurface,
            returnedSurface: returnedSurface,
            returnedCatalog: returnedCatalog,
            offerInputs: offerInputs,
            offerExpiresAt: offerExpiresAt,
            projectionRevision: runCatalogProjectionRevision
        )
        runCatalogObservationByRunID[runID] = observation
        catalogDiagnosticsSink.record(.catalogPublished(
            runID: runID,
            tabID: routeToken?.observerEndpoint.tabID,
            connectionID: routeToken?.connectionID,
            revision: runCatalogProjectionRevision,
            routingGeneration: routeToken?.routingAuthorityGeneration,
            lifecycleGeneration: routeToken?.connectionLifecycleGeneration,
            routePresent: routeToken != nil,
            catalog: hasAgentSessionLink,
            outbound: hasActiveOutboundLink
        ))
        let projection = observation.projection
        // Retirement settles the existing cohort before another owner can publish.
        if supersedesWaiters {
            settleRunCatalogWaiters(for: runID, projection: projection, superseded: true)
        }
        return projection
    }

    func deliverRunCatalogObservation(
        _ projection: AgentSessionLinkRunCatalogProjection,
        supersedesWaiters: Bool = false
    ) async {
        let runID = projection.runID
        #if DEBUG
            await debugSuspendRunCatalogPublicationBeforeMainActorIfRequested()
        #endif
        await MainActor.run {
            WindowStatesManager.shared.agentSessionLinkPublishRunCatalogProjection(projection)
        }
        guard runCatalogObservationByRunID[runID]?.projectionRevision == projection.projectionRevision else {
            return
        }
        if !supersedesWaiters {
            settleRunCatalogWaiters(for: runID, projection: projection, superseded: false)
        }
    }

    @discardableResult
    private func invalidateRunCatalogObservation(
        runID: UUID,
        preserving routeToken: AgentSessionLinkRunCatalogRouteToken? = nil,
        supersedesWaiters: Bool
    ) async -> AgentSessionLinkRunCatalogProjection {
        await publishRunCatalogObservation(
            runID: runID,
            routeToken: routeToken ?? runCatalogObservationByRunID[runID]?.routeToken,
            hasAgentSessionLink: nil,
            hasAnyActiveLink: nil,
            hasActiveOutboundLink: nil,
            supersedesWaiters: supersedesWaiters
        )
    }

    func terminateRunCatalogObservation(runID: UUID) async {
        guard let ownedObservation = runCatalogObservationByRunID[runID] else {
            guard runCatalogWaitersByRunID[runID] != nil else { return }
            let projection = await publishRunCatalogObservation(
                runID: runID,
                routeToken: nil,
                hasAgentSessionLink: nil,
                hasAnyActiveLink: nil,
                hasActiveOutboundLink: nil,
                supersedesWaiters: true,
                origin: .retirement
            )
            if runCatalogObservationByRunID[runID]?.projectionRevision == projection.projectionRevision {
                runCatalogObservationByRunID.removeValue(forKey: runID)
            }
            return
        }
        let projection = await publishRunCatalogObservation(
            runID: runID,
            routeToken: ownedObservation.routeToken,
            hasAgentSessionLink: nil,
            hasAnyActiveLink: nil,
            hasActiveOutboundLink: nil,
            supersedesWaiters: true,
            origin: .retirement
        )
        guard runCatalogObservationByRunID[runID]?.projectionRevision == projection.projectionRevision else { return }
        runCatalogObservationByRunID.removeValue(forKey: runID)
    }

    func terminateRunCatalogObservation(
        runID: UUID,
        ownedByConnectionID connectionID: UUID,
        lifecycleGeneration: UInt64
    ) async {
        guard let routeToken = runCatalogObservationByRunID[runID]?.routeToken,
              routeToken.connectionID == connectionID,
              routeToken.connectionLifecycleGeneration == lifecycleGeneration
        else { return }
        await terminateRunCatalogObservation(runID: runID)
    }

    func retractRunCatalogObservationBeforeHandover(
        runID: UUID,
        successorConnectionID: UUID
    ) async {
        guard let routeToken = runCatalogObservationByRunID[runID]?.routeToken,
              routeToken.connectionID != successorConnectionID
        else { return }
        _ = await publishRunCatalogObservation(
            runID: runID,
            // Keep the predecessor address long enough to deliver the unready projection to
            // its owning view model. A nil token cannot be routed by WindowStatesManager and
            // would leave the old ready projection cached until the successor lists tools.
            routeToken: routeToken,
            hasAgentSessionLink: nil,
            hasAnyActiveLink: nil,
            hasActiveOutboundLink: nil,
            supersedesWaiters: true
        )
    }

    func settleRunCatalogWaiters(
        for runID: UUID,
        projection: AgentSessionLinkRunCatalogProjection,
        superseded: Bool
    ) {
        guard let waiters = runCatalogWaitersByRunID[runID] else { return }
        for (waiterID, waiter) in waiters {
            let outcome: AgentSessionLinkRunCatalogWaitOutcome? = if projection.projectionRevision >= waiter.minimumRevision,
                                                                     projection.isReady,
                                                                     projection.routeToken?.observerEndpoint == waiter.observerEndpoint
            {
                .ready(projection)
            } else if superseded, projection.projectionRevision > waiter.minimumRevision {
                .superseded
            } else {
                nil
            }
            guard let outcome else { continue }
            runCatalogWaitersByRunID[runID]?.removeValue(forKey: waiterID)
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(returning: outcome)
        }
        if runCatalogWaitersByRunID[runID]?.isEmpty == true {
            runCatalogWaitersByRunID.removeValue(forKey: runID)
        }
    }

    private func finishRunCatalogWaiter(
        runID: UUID,
        waiterID: UUID,
        outcome: AgentSessionLinkRunCatalogWaitOutcome
    ) {
        guard let waiter = runCatalogWaitersByRunID[runID]?.removeValue(forKey: waiterID) else { return }
        waiter.timeoutTask?.cancel()
        if runCatalogWaitersByRunID[runID]?.isEmpty == true {
            runCatalogWaitersByRunID.removeValue(forKey: runID)
        }
        waiter.continuation.resume(returning: outcome)
    }

    /// - Parameter expectedRouteToken: the route token the caller has already determined to be
    ///   authoritative, or nil when it has none.
    ///
    ///   When a token is supplied, the fast path below must not hand back an observation carrying a
    ///   *different* one: the caller would reject it immediately, and because the shortcut returns
    ///   before a waiter is registered, the relist that would refresh the observation never runs.
    ///   The caller then fails closed with `.unavailable` in the same millisecond, which no amount
    ///   of retrying can clear. Falling through instead lets the relist resolve the disagreement.
    ///
    ///   When the caller has no authoritative token, a ready observation is still returned so it can
    ///   apply its own rejection: waiting cannot help, because the token is recomputed from live
    ///   route state rather than produced by the catalog.
    func awaitRunCatalogReadiness(
        runID: UUID,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        expectedRouteToken: AgentSessionLinkRunCatalogRouteToken?,
        timeout: TimeInterval
    ) async -> AgentSessionLinkRunCatalogWaitOutcome {
        if let projection = runCatalogObservationByRunID[runID]?.projection,
           projection.isReady,
           projection.routeToken?.observerEndpoint == observerEndpoint,
           expectedRouteToken == nil || projection.routeToken == expectedRouteToken
        {
            return .ready(projection)
        }
        if Task.isCancelled {
            return .cancelled
        }
        let minimumRevision = runCatalogProjectionRevision
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeoutTask = Task { [weak self] in
                    let nanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
                    do {
                        try await Task.sleep(nanoseconds: nanoseconds)
                    } catch {
                        return
                    }
                    await self?.finishRunCatalogWaiter(runID: runID, waiterID: waiterID, outcome: .timedOut)
                }
                runCatalogWaitersByRunID[runID, default: [:]][waiterID] = RunCatalogWaiter(
                    observerEndpoint: observerEndpoint,
                    minimumRevision: minimumRevision,
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
                // Registered first, so the re-list this triggers cannot settle ahead of the waiter.
                Task { [weak self] in
                    await self?.requestRunCatalogRelist(runID: runID, waiterID: waiterID)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.finishRunCatalogWaiter(runID: runID, waiterID: waiterID, outcome: .cancelled)
            }
        }
    }

    /// Asks this run's live connections to re-read their tool catalog.
    ///
    /// Catalog observations are keyed per run, but a provider that keeps one long-lived MCP
    /// connection across runs (the Claude native runtime) reuses a connection whose last
    /// `tools/list` predates the run being qualified. `notifyToolListChangedForAgentSession` only
    /// fires when a link changes while a run is already active, so a link added to an idle session
    /// leaves the next run with no observation and nothing that would ever produce one. Waiting
    /// alone could then only time out, which surfaced as a refused send for an overseer that was
    /// correctly linked.
    ///
    /// Retirement or cancellation can settle this waiter before its task runs. An old waiter
    /// cannot invalidate a successor catalog that happens to reuse the same run ID.
    private func requestRunCatalogRelist(runID: UUID, waiterID: UUID) async {
        guard runCatalogWaitersByRunID[runID]?[waiterID] != nil else { return }
        advanceRunCatalogCausalWatermark(for: runID)
        for (connectionID, mappedRunID) in runIDByConnectionID
            where mappedRunID == runID && !connectionsBeingRemoved.contains(connectionID)
        {
            guard runCatalogWaitersByRunID[runID]?[waiterID] != nil else { return }
            guard runIDByConnectionID[connectionID] == runID,
                  pendingPolicyApplicationIDByConnectionID[connectionID] == nil,
                  pendingPolicyApplicationIDByRunID[runID] == nil else { continue }
            await notifyToolListChanged(connectionID: connectionID)
        }
    }

    /// Re-advertises the catalog for every live connection owned by one Agent session.
    ///
    /// Used when that session's exact inbound or outbound link membership changes. Selection begins
    /// at session UUID scope because one UUID can own several live runs, but every candidate connection
    /// recomputes against its full routed endpoint before a notification is emitted. A duplicate
    /// incarnation therefore receives no catalog grant from the incarnation the user linked.
    ///
    struct AgentSessionRelistRecipient {
        let connectionID: UUID
        let runID: UUID
        let routeID: Int
        let tabID: UUID
        let routeOwner: MCPHostRouteResources?
        let policyID: UUID?
        let admissionRevision: UUID
        let routingGeneration: UInt64?
        let lifecycleGeneration: UInt64?
    }

    private func isCurrentAgentSessionRelistRecipient(_ recipient: AgentSessionRelistRecipient) -> Bool {
        let connectionID = recipient.connectionID
        guard !connectionsBeingRemoved.contains(connectionID), runIDByConnectionID[connectionID] == recipient.runID,
              connectionLifecycleGenerationByID[connectionID] == recipient.lifecycleGeneration,
              runRoutingAuthorityGenerationByRunID[recipient.runID] == recipient.routingGeneration,
              let state = runPolicyStateByRunID[recipient.runID], state.admissionRevision == recipient.admissionRevision,
              state.cleanupReceipt?.policyID == recipient.policyID else { return false }
        if let receipt = state.cleanupReceipt, !ownsRunRegistration(receipt) { return false }
        return recipient.routeOwner?.identity.kind != .independent
            || runCleanupOwnershipByConnectionID[connectionID]?.policyID == recipient.policyID
    }

    /// - Parameter forceRelist: relist even when every link fact is unchanged. Delegation-scope
    ///   changes alter `session_admin` eligibility without touching any link fact.
    func notifyToolListChangedForAgentSession(_ sessionID: UUID, forceRelist: Bool = false) async {
        let candidates = runIDByConnectionID.compactMap { connectionID, runID -> AgentSessionRelistRecipient? in
            guard let state = runPolicyStateByRunID[runID], state.purpose == .agentModeRun,
                  let tabID = state.tabID else { return nil }
            let recipient = AgentSessionRelistRecipient(
                connectionID: connectionID, runID: runID, routeID: state.windowID, tabID: tabID,
                routeOwner: state.cleanupReceipt?.routeOwner, policyID: state.cleanupReceipt?.policyID,
                admissionRevision: state.admissionRevision, routingGeneration: runRoutingAuthorityGenerationByRunID[runID],
                lifecycleGeneration: connectionLifecycleGenerationByID[connectionID]
            )
            return isCurrentAgentSessionRelistRecipient(recipient) ? recipient : nil
        }
        guard !candidates.isEmpty else { return }
        let matching = await MainActor.run {
            candidates.filter { recipient in
                if let owner = recipient.routeOwner, owner.identity.kind == .independent {
                    let bindings = owner.runRouteBindings
                    guard owner.identity.routeID == recipient.routeID, !owner.isClosing,
                          bindings.connectionID(forRunID: recipient.runID) == recipient.connectionID,
                          bindings.cleanupOwnership(for: recipient.connectionID)?.policyID == recipient.policyID,
                          let context = bindings.tabContextByConnectionID[recipient.connectionID],
                          context.runID == recipient.runID, context.tabID == recipient.tabID else { return false }
                    return context.activeAgentSessionID == sessionID
                }
                return WindowStatesManager.shared.window(withID: recipient.routeID)?
                    .agentModeViewModel.sessions[recipient.tabID]?.activeAgentSessionID == sessionID
            }
        }
        for recipient in matching {
            let connectionID = recipient.connectionID
            let runID = recipient.runID
            guard isCurrentAgentSessionRelistRecipient(recipient),
                  let incarnation = runCatalogSocketIncarnation(for: connectionID),
                  pendingPolicyApplicationIDByRunID[runID] == nil,
                  pendingPolicyApplicationIDByConnectionID[connectionID] == nil else { continue }
            advanceRunCatalogCausalWatermark(for: runID, onlyIfTracked: false)
            guard let watermark = runCatalogCausalWatermarkByRunID[runID] else { continue }
            let initialRevision = runCatalogObservationByRunID[runID]?.projectionRevision ?? 0
            let snapshot = await liveSessionLinkGrantSnapshot(connectionID: connectionID)
            let routeToken = snapshot?.routeToken
            // Uncertain sampling is not an authoritative change in the catalog. An existing
            // projection on this live client is independently reproved when it is consumed.
            if snapshot == nil {
                let liveRoute = await authoritativeRunCatalogRouteToken(for: runID)
                guard isCurrentAgentSessionRelistRecipient(recipient),
                      runCatalogSocketIsCurrent(incarnation),
                      pendingPolicyApplicationIDByRunID[runID] == nil,
                      pendingPolicyApplicationIDByConnectionID[connectionID] == nil,
                      runCatalogCausalWatermarkByRunID[runID] == watermark else { continue }
                if let liveRoute {
                    guard liveRoute.connectionID == connectionID,
                          liveRoute.connectionLifecycleGeneration == incarnation.lifecycleGeneration,
                          liveRoute.observerEndpoint.sessionID == sessionID,
                          isCurrentCatalogRouteToken(liveRoute) else { continue }
                    await notifyToolListChanged(connectionID: connectionID)
                    continue
                }
                guard let observedRoute = runCatalogObservationByRunID[runID]?.routeToken,
                      observedRoute.connectionID == connectionID,
                      observedRoute.connectionLifecycleGeneration == incarnation.lifecycleGeneration else { continue }
            }
            guard isCurrentAgentSessionRelistRecipient(recipient),
                  routeToken.map({ $0.observerEndpoint.sessionID == sessionID }) ?? true else { continue }
            let computedSurface = await expectedSessionLinkCatalogSurface(connectionID: connectionID, snapshot: snapshot)
            guard isCurrentAgentSessionRelistRecipient(recipient),
                  runCatalogSocketIsCurrent(incarnation),
                  runCatalogCausalWatermarkByRunID[runID] == watermark,
                  pendingPolicyApplicationIDByRunID[runID] == nil,
                  pendingPolicyApplicationIDByConnectionID[connectionID] == nil,
                  routeToken == nil || isCurrentCatalogRouteToken(routeToken) else { continue }
            let observation = runCatalogObservationByRunID[runID]
            if (observation?.projectionRevision ?? 0) > initialRevision {
                // A newer owner already published during shaping. Its expected fingerprint covers
                // configuration/client shaping as well as membership; role equality cannot make
                // this older computation authoritative again.
                await notifyToolListChanged(connectionID: connectionID)
                continue
            }
            let expectedSurface = computedSurface
            let hasAnyActiveLink = snapshot?.hasAnyActiveLink
            let hasActiveOutboundLink = snapshot?.hasActiveOutboundLink
            if !forceRelist,
               let routeToken, let observedRoute = observation?.routeToken,
               observedRoute.hasSameClientIncarnation(as: routeToken),
               observation?.expectedSurface == expectedSurface,
               observation?.returnedSurface == expectedSurface,
               observation?.hasAnyActiveLink == hasAnyActiveLink,
               observation?.hasActiveOutboundLink == hasActiveOutboundLink
            {
                continue
            }

            if routeToken == nil,
               let observedRouteToken = observation?.routeToken,
               observedRouteToken.connectionID != connectionID
               || observedRouteToken.connectionLifecycleGeneration != connectionLifecycleGenerationByID[connectionID]
            {
                continue
            }
            let sameRoute = observation?.routeToken == routeToken
            let returnedPresence = sameRoute
                ? observation?.hasAgentSessionLink
                : nil
            _ = await publishRunCatalogObservation(
                runID: runID,
                routeToken: routeToken ?? observation?.routeToken,
                hasAgentSessionLink: returnedPresence,
                hasAnyActiveLink: hasAnyActiveLink,
                hasActiveOutboundLink: hasActiveOutboundLink,
                expectedSurface: expectedSurface,
                returnedSurface: sameRoute ? observation?.returnedSurface : nil,
                supersedesWaiters: false,
                origin: sameRoute ? (observation?.origin ?? .invalidation) : .invalidation
            )
            if isCurrentAgentSessionRelistRecipient(recipient), runCatalogSocketIsCurrent(incarnation) {
                await notifyToolListChanged(connectionID: connectionID)
            }
        }
    }

    func agentSessionLinkCatalogDiagnosticContext(
        for connectionID: UUID
    ) -> (runID: UUID?, tabID: UUID?) {
        let runID = runIDByConnectionID[connectionID]
        return (runID, runID.flatMap { runPolicyStateByRunID[$0]?.tabID })
    }

    #if DEBUG
        private func debugPolicyDiagnosticFields(
            connectionID: UUID,
            policy: EffectiveConnectionPolicy? = nil,
            extra: [String: String] = [:]
        ) -> [String: String] {
            let effective = policy ?? effectivePolicyState(for: connectionID)
            let runID = runIDByConnectionID[connectionID]
            let runState = runID.flatMap { runPolicyStateByRunID[$0] }
            var fields = extra
            fields["connectionID"] = connectionID.uuidString
            fields["runID"] = runID?.uuidString ?? "nil"
            fields["tabID"] = runState?.tabID?.uuidString ?? "nil"
            fields["windowID"] = presentationWindowByConnection[connectionID].map(String.init) ?? runState.map { String($0.windowID) } ?? "nil"
            fields["purpose"] = effective.purpose.rawValue
            fields["taskLabel"] = effective.taskLabelKind?.rawValue ?? "nil"
            fields["additionalTools"] = Self.debugDescribeToolSet(effective.additional)
            fields["restrictedTools"] = Self.debugDescribeToolSet(effective.restricted)
            fields["preassigned"] = String(effective.preassigned)
            fields["allowsAgentExternalControlTools"] = String(effective.allowsAgentExternalControlTools)
            fields["hasRunPolicy"] = String(runState != nil)
            return fields
        }

        static func debugDescribeToolSet(_ tools: Set<String>) -> String {
            guard !tools.isEmpty else { return "[]" }
            return "[" + tools.sorted().joined(separator: ",") + "]"
        }

        func debugPolicyDiagnostic(_ name: String, connectionID: UUID, policy: EffectiveConnectionPolicy? = nil, extra: [String: String] = [:]) {
            perfRecorder.event(
                "mcp.policy.\(name)",
                fields: debugPolicyDiagnosticFields(connectionID: connectionID, policy: policy, extra: extra)
            )
        }
    #endif

    func clearWindowSelectionIfClosed(_ windowID: Int) {
        let toClear = presentationWindowByConnection.filter { $0.value == windowID }.map(\.key)
        for cid in toClear {
            presentationWindowByConnection[cid] = nil
            resolvedPresentationWindowByConnection[cid] = nil // Keep both maps consistent
            setConnectionRunID(nil, for: cid)
        }

        // Window close authoritatively removes this bucket; deferred exact-ID completions are no-ops.
        removeActiveToolScopesForWindow(windowID)
        codeStructureSettlementLimitNoticeByWindowID.removeValue(forKey: windowID)

        // Remove stale run→window cache entries for the closed window.
        let staleRunIDs = presentationWindowByRun.compactMap { runID, mappedWindowID in
            mappedWindowID == windowID ? runID : nil
        }
        for runID in staleRunIDs {
            presentationWindowByRun.removeValue(forKey: runID)
        }
        if !staleRunIDs.isEmpty {
            let staleRunIDSet = Set(staleRunIDs)
            let staleConnections = runIDByConnectionID.compactMap { connectionID, runID in
                staleRunIDSet.contains(runID) ? connectionID : nil
            }
            for connectionID in staleConnections {
                setConnectionRunID(nil, for: connectionID)
            }
        }
        dashboardDidChangeHook?()

        // Remove in-memory mapping to this window (nested structure: clientID -> sessionKey -> windowID)
        let clientIDs = Array(lastWindowByClientSession.keys)
        for clientID in clientIDs {
            guard var sessionMap = lastWindowByClientSession[clientID] else { continue }
            let sessionsToClear = sessionMap.filter { $0.value == windowID }.map(\.key)
            for sessionKey in sessionsToClear {
                sessionMap.removeValue(forKey: sessionKey)
            }
            if sessionMap.isEmpty {
                lastWindowByClientSession.removeValue(forKey: clientID)
            } else {
                lastWindowByClientSession[clientID] = sessionMap
            }
        }

        // Update routingState.records to null out invalid lastWindowID
        var stateChanged = false
        let recordKeys = Array(routingState.records.keys)
        for clientID in recordKeys {
            guard let records = routingState.records[clientID] else { continue }
            var changed = false
            let updated = records.map { record -> MCPRoutingState.ClientRecord in
                var r = record
                if r.lastWindowID == windowID {
                    r.lastWindowID = nil
                    changed = true
                }
                return r
            }
            if changed {
                routingState.records[clientID] = updated
                stateChanged = true
            }
        }
        if stateChanged {
            saveRoutingState()
        }
    }

    /// Ensures a connection has a window binding when the choice is unambiguous.
    /// This provides a single-window fallback for early protocol calls (tools/list, handshake)
    /// that occur before explicit window selection.
    ///
    /// Returns the effective window ID if binding is unambiguous, nil if multi-window ambiguity exists.
    ///
    /// Binding logic:
    /// 1. Resolve persisted stable affinity before inferred binding
    /// 2. Preserve an existing explicit/authoritative mapping
    /// 3. Retain separately owned live-run affinity
    /// 4. If exactly one MCP-enabled window exists → bind to it
    /// 5. If connection was established during single-window mode → bind to first MCP-enabled window
    /// 6. If multi-window mode is not effectively active → bind to first MCP-enabled window
    /// 7. Otherwise → nil (multi-window ambiguous, caller should fail closed or prompt selection)
    func ensureWindowBindingIfUnambiguous(connectionID: UUID, reason: String) async -> Int? {
        // Resolve persisted stable affinity before considering any inferred binding.
        // A live-run affinity is checked separately below and remains its own authority.
        let persistedResolution = await persistedRoutingResolution(for: connectionID)

        // Preserve an explicit or already-authoritative binding exactly as before.
        if let existing = presentationWindowByConnection[connectionID] {
            return existing
        }

        if let liveAffinity = liveRunAffinity(for: connectionID) {
            connectionLog("\(reason): retaining live-run affinity for connection \(connectionID) at window \(liveAffinity.windowID)")
            return liveAffinity.windowID
        }

        switch persistedResolution {
        case let .resolved(windowID):
            guard await setAutomaticConnectionWindowMapping(connectionID, windowID: windowID) else {
                return nil
            }
            connectionLog("\(reason): restored persisted affinity for connection \(connectionID) to window \(windowID)")
            return windowID
        case .unresolved:
            connectionLog("\(reason): retaining unresolved persisted affinity for connection \(connectionID); refusing inferred window binding")
            return nil
        case .none:
            break
        }

        // Get window state on MainActor
        let (mcpEnabledWindows, multiWindowEffective) = await MainActor.run {
            let windows = WindowStatesManager.shared.allWindows.filter(\.mcpServer.windowToolsEnabled)
            let effective = WindowStatesManager.shared.isMultiWindowModeEffectivelyActive
            return (windows, effective)
        }

        // Single MCP-enabled window → unambiguous binding
        if mcpEnabledWindows.count == 1, let window = mcpEnabledWindows.first {
            let windowID = window.windowID
            guard await setAutomaticConnectionWindowMapping(connectionID, windowID: windowID) else {
                return nil
            }
            connectionLog("\(reason): auto-bound connection \(connectionID) to single MCP-enabled window \(windowID)")
            return windowID
        }

        // Connection established during single-window mode stays bound.
        // If capture is missing, treat as unknown and only infer single-window when
        // current mode is also effectively single-window.
        let connectedDuringSingleWindow: Bool
        if let recordedWindowCount = windowCountAtConnectionTime[connectionID] {
            connectedDuringSingleWindow = recordedWindowCount == 1
        } else {
            connectedDuringSingleWindow = !multiWindowEffective && mcpEnabledWindows.count <= 1
            if multiWindowEffective {
                connectionLog("\(reason): missing connection-time window count for \(connectionID); treating as multi-window")
            }
        }
        if connectedDuringSingleWindow || !multiWindowEffective {
            if let firstWindow = await WindowStatesManager.shared.firstMCPEnabledWindow() {
                let windowID = firstWindow.windowID
                guard await setAutomaticConnectionWindowMapping(connectionID, windowID: windowID) else {
                    return nil
                }
                let bindReason = connectedDuringSingleWindow ? "single-window-at-connect" : "single-window-mode"
                connectionLog("\(reason): auto-bound connection \(connectionID) to window \(windowID) (\(bindReason))")
                return windowID
            }
        }

        // Multi-window ambiguous - caller must handle
        connectionLog("\(reason): connection \(connectionID) has no unambiguous window binding (multi-window active)")
        return nil
    }

    // ------------------------------------------------------------------

    func currentClientIdentifier() -> String? {
        guard let connectionID = Self.currentConnectionID else { return nil }
        if let admitted = clientIDByConnection[connectionID] {
            return admitted
        }
        if let pending = pendingConnections[connectionID] {
            return pending
        }
        return nil
    }

    func currentConnectionWindowID() -> Int? {
        guard let connectionID = Self.currentConnectionID else { return nil }
        return presentationWindowByConnection[connectionID]
    }

    func currentConnectionUUID() -> UUID? {
        Self.currentConnectionID
    }

    func requestTimelineConnectionGeneration(for connectionID: UUID) -> UInt64? {
        connectionLifecycleGenerationByID[connectionID]
    }

    /// Runs the given async operation with the TaskLocal connectionID and lifecycle correlation set.
    /// Use this to propagate the connection context across Task boundaries.
    nonisolated static func withConnectionID<T>(
        _ connectionID: UUID?,
        lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil,
        progressHandle: MCPDomainRequestProgressHandle? = nil,
        operation: () async throws -> T
    ) async rethrows -> T {
        // Nested window-tool dispatches re-establish the connection TaskLocal.
        // Preserve an already-authorized request progress state unless the caller
        // supplies a new one for a new top-level request.
        let effectiveProgressState = progressHandle
            ?? (connectionID == currentConnectionID ? currentProgressState : nil)
        return try await currentProgressStateTaskLocal.withValue(effectiveProgressState) {
            #if DEBUG || EDIT_FLOW_PERF
                let effectiveLifecycleCorrelation = lifecycleCorrelation ?? EditFlowPerf.currentLifecycleCorrelation
                guard let effectiveLifecycleCorrelation else {
                    return try await currentConnectionIDTaskLocal.withValue(connectionID, operation: operation)
                }
                return try await EditFlowPerf.currentLifecycleCorrelationTaskLocal.withValue(effectiveLifecycleCorrelation) {
                    try await currentConnectionIDTaskLocal.withValue(connectionID, operation: operation)
                }
            #else
                return try await currentConnectionIDTaskLocal.withValue(connectionID, operation: operation)
            #endif
        }
    }

    func clientIdentifier(forConnection id: UUID) -> String? {
        if let admitted = clientIDByConnection[id] {
            return admitted
        }
        if let pending = pendingConnections[id] {
            return pending
        }
        return nil
    }

    /// Returns the run purpose for a connection, used for UI routing (e.g., ask_user).
    func runPurpose(for connectionID: UUID) -> MCPRunPurpose {
        runPurposeByConnection[connectionID] ?? .unknown
    }

    /// Reads a connection's purpose, window binding, and cached run ID atomically in one actor hop.
    func connectionExecutionRoutingSnapshot(for connectionID: UUID) -> MCPConnectionExecutionRoutingSnapshot {
        .init(purpose: runPurposeByConnection[connectionID] ?? .unknown, selectedWindowID: presentationWindowByConnection[connectionID], cachedRunID: runIDByConnectionID[connectionID])
    }

    func setRunPurpose(_ purpose: MCPRunPurpose, for connectionID: UUID) {
        setConnectionRunPurpose(purpose, for: connectionID)
    }

    func hasCachedRunPolicyState(for runID: UUID) -> Bool {
        runPolicyStateByRunID[runID] != nil
    }

    func cachedRunPolicyWindowID(for runID: UUID) -> Int? {
        runPolicyStateByRunID[runID]?.windowID
    }

    func reusableWindowForClient(newConnectionID: UUID, clientName: String) async -> Int? {
        // Same-client reuse is inferred routing. It must not outrank a live run or
        // a persisted stable affinity that is unresolved/different.
        if liveRunAffinity(for: newConnectionID) != nil {
            return nil
        }
        let persistedResolution = await persistedRoutingResolution(for: newConnectionID)
        if case .unresolved = persistedResolution {
            return nil
        }

        for (existingID, windowID) in presentationWindowByConnection where existingID != newConnectionID {
            guard MCPClientIdentity.matches(clientIDByConnection[existingID], clientName) else { continue }
            if case let .resolved(preferredWindowID) = persistedResolution,
               preferredWindowID != windowID
            {
                continue
            }
            if let existingManager = connections[existingID] {
                let existingViable = await existingManager.isViableForRetention()
                if existingViable {
                    // Existing connection is healthy; do not auto-route the newcomer.
                    return nil
                } else {
                    return windowID
                }
            } else {
                return windowID
            }
        }
        return nil
    }

    private func liveRunAffinity(for connectionID: UUID) -> LiveRunAffinity? {
        guard let clientName = clientIdentifier(forConnection: connectionID) else {
            return nil
        }
        let sessionKey = connections[connectionID]?.capabilityToken ?? capabilityTokenByConnection[connectionID]
        return preferredLiveRunAffinity(for: clientName, sessionKey: sessionKey)
    }

    func setAutomaticConnectionWindowMapping(_ connectionID: UUID, windowID: Int) async -> Bool {
        // Re-check immediately before publication: this setter is the last boundary
        // before presentationWindowByConnection and durable routing state can change.
        if liveRunAffinity(for: connectionID) != nil {
            return false
        }
        switch await persistedRoutingResolution(for: connectionID) {
        case .none:
            setConnectionWindowMapping(connectionID, windowID: windowID)
            return true
        case let .resolved(preferredWindowID) where preferredWindowID == windowID:
            setConnectionWindowMapping(connectionID, windowID: windowID)
            return true
        case .resolved, .unresolved:
            connectionLog("Refusing automatic window mapping for connection \(connectionID) to window \(windowID) because persisted affinity is not an exact stable match")
            return false
        }
    }

    /// Get the runID associated with a connection (if any)
    /// Fast path uses actor-local cache; fallback checks both window and independent routes.
    func runIDForConnection(_ connectionID: UUID) async -> UUID? {
        if let cachedRunID = runIDByConnectionID[connectionID] {
            return cachedRunID
        }

        let resolved = await { @MainActor () -> (runID: UUID, identity: MCPHostRouteIdentity, ownership: MCPRunRoutingCleanupReceipt.MappingOwnership?)? in
            for owner in await Self.liveRouteOwners() {
                guard let candidateRunID = owner.runRouteBindings.connectionIDToRunID[connectionID],
                      let runID = Self.validatedLiveRunID(
                          candidateRunID: candidateRunID,
                          connectionID: connectionID,
                          connectionIDByRunID: owner.runRouteBindings.connectionIDByRunID,
                          connectionIDToRunID: owner.runRouteBindings.connectionIDToRunID
                      ),
                      owner.runRouteBindings.hasCurrentMapping(runID: runID, connectionID: connectionID)
                else {
                    continue
                }
                return (runID, owner.identity, owner.runRouteBindings.cleanupOwnership(for: connectionID))
            }
            return nil
        }()
        guard let resolved, resolved.ownership?.isConsumed != true else {
            connectionLog("runIDForConnection: no run mapping found for connection \(connectionID)")
            return nil
        }

        // Only the policy owner can publish or clear its actor-side cache. A
        // fallback lookup suspended across teardown must not recreate that cache.
        if resolved.identity.kind != .independent, resolved.ownership == nil {
            setConnectionRunID(resolved.runID, for: connectionID)
            presentationWindowByRun[resolved.runID] = resolved.identity.routeID
        }
        return resolved.runID
    }

    /// Rechecks committed route authority after a waiter deadline.
    ///
    /// The MainActor forward mapping deterministically identifies the candidate connection.
    /// Actor-owned application, policy identity, expected window/tab, and connection liveness
    /// are then sampled on both sides of a second MainActor mapping validation.
    func isRunRouteAuthoritativelyCommitted(
        runID: UUID,
        windowID: Int,
        tabID: UUID?,
        expectedAgentPID: pid_t? = nil,
        registration: MCPRunRoutingCleanupReceipt? = nil
    ) async -> Bool {
        guard registration.map({ ownsRunRegistration($0) && $0.runID == runID && $0.routeID == windowID }) ?? true else { return false }
        let connectionID = await MainActor.run { () -> UUID? in
            let bindings: MCPRunRouteBindings? = if let registration { registration.routeOwner?.runRouteBindings }
            else { WindowStatesManager.shared.window(withID: windowID)?.mcpServer.runRouteBindings }
            guard let bindings, let connectionID = bindings.connectionIDByRunID[runID],
                  bindings.hasCurrentMapping(runID: runID, connectionID: connectionID, expectedTabID: tabID)
            else { return nil }
            return connectionID
        }
        guard registration.map(ownsRunRegistration) ?? true,
              let connectionID,
              let actorSnapshot = authoritativeRunRouteActorSnapshot(
                  runID: runID,
                  connectionID: connectionID,
                  windowID: windowID,
                  tabID: tabID
              )
        else { return false }
        if let expectedAgentPID {
            guard let observedPeerPID = actorSnapshot.observedPeerPID,
                  isAncestor(expectedPIDs: [expectedAgentPID], ofPid: pid_t(observedPeerPID))
            else { return false }
        }

        let mappingIsStillCurrent = await MainActor.run {
            let bindings: MCPRunRouteBindings? = if let registration { registration.routeOwner?.runRouteBindings }
            else { WindowStatesManager.shared.window(withID: windowID)?.mcpServer.runRouteBindings }
            return bindings?.hasCurrentMapping(runID: runID, connectionID: connectionID, expectedTabID: tabID) == true
        }
        guard registration.map(ownsRunRegistration) ?? true, mappingIsStillCurrent,
              let revalidatedActorSnapshot = authoritativeRunRouteActorSnapshot(
                  runID: runID,
                  connectionID: connectionID,
                  windowID: windowID,
                  tabID: tabID
              ),
              revalidatedActorSnapshot == actorSnapshot
        else { return false }
        return true
    }

    /// Final synchronous lifecycle fence for a previously actor-qualified provider route.
    /// Reads the same removal/generation state as the actor, not a delayed catalog projection.
    nonisolated func hasLiveProviderInputConnection(_ token: AgentSessionLinkRunCatalogRouteToken) -> Bool {
        connectionLifecycleState.isLive(
            connectionID: token.connectionID,
            generation: token.connectionLifecycleGeneration
        )
    }

    private struct RunCatalogEndpointProjection: Equatable {
        let connectionID: UUID
        let endpoint: DomainAgentSessionLinkEndpointIdentity
    }

    private func runCatalogEndpointProjection(
        runID: UUID, windowID: Int, tabID: UUID, workspaceID: UUID?,
        registration: MCPRunRoutingCleanupReceipt?
    ) async -> RunCatalogEndpointProjection? {
        await MainActor.run {
            if let registration, let owner = registration.routeOwner {
                guard let workspaceID, let connectionID = owner.runRouteBindings.connectionID(forRunID: runID),
                      let endpoint = owner.registeredModelObserverEndpoint(
                          registration: registration, connectionID: connectionID, workspaceID: workspaceID, tabID: tabID
                      )
                else { return nil }
                return .init(connectionID: connectionID, endpoint: endpoint)
            }
            guard let window = WindowStatesManager.shared.window(withID: windowID),
                  let connectionID = window.mcpServer.runRouteBindings.connectionID(forRunID: runID),
                  window.mcpServer.runRouteBindings.hasCurrentMapping(
                      runID: runID, connectionID: connectionID, expectedTabID: tabID
                  ),
                  let endpoint = window.agentModeViewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: tabID),
                  endpoint.windowID == windowID
            else { return nil }
            return .init(connectionID: connectionID, endpoint: endpoint)
        }
    }

    func overseerWorkspaceOpenRouteToken(
        runID: UUID, windowID: Int, tabID: UUID
    ) async -> AgentSessionLinkRunCatalogRouteToken? {
        guard let token = await authoritativeRunCatalogRouteToken(runID: runID, windowID: windowID, tabID: tabID),
              let state = runPolicyStateByRunID[runID], state.taskLabelKind != .explore else { return nil }
        return token
    }

    /// Returns exact actor-owned route/policy/connection proof, independently of catalog discovery.
    func authoritativeRunCatalogRouteToken(
        runID: UUID,
        windowID: Int,
        tabID: UUID
    ) async -> AgentSessionLinkRunCatalogRouteToken? {
        let state = runPolicyStateByRunID[runID]
        let workspaceID = state?.workspaceID
        let registration = state?.cleanupReceipt
        func originalPolicyIsCurrent() -> Bool {
            guard let registration, registration.routeOwner != nil else {
                return runPolicyStateByRunID[runID]?.cleanupReceipt?.routeOwner == nil
            }
            return registration.runID == runID && registration.routeID == windowID && ownsRunRegistration(registration)
        }
        guard originalPolicyIsCurrent(), let candidate = await runCatalogEndpointProjection(
            runID: runID, windowID: windowID, tabID: tabID, workspaceID: workspaceID, registration: registration
        ), originalPolicyIsCurrent() else { return nil }
        let connectionID = candidate.connectionID
        guard let actorSnapshot = authoritativeRunRouteActorSnapshot(
            runID: runID, connectionID: connectionID, windowID: windowID, tabID: tabID
        ), let routingAuthorityGeneration = runRoutingAuthorityGenerationByRunID[runID],
        let connectionLifecycleGeneration = actorSnapshot.connectionLifecycleGeneration
        else { return nil }

        let revalidated = await runCatalogEndpointProjection(
            runID: runID, windowID: windowID, tabID: tabID, workspaceID: workspaceID, registration: registration
        )
        guard revalidated == candidate, originalPolicyIsCurrent(),
              let revalidatedActorSnapshot = authoritativeRunRouteActorSnapshot(
                  runID: runID, connectionID: connectionID, windowID: windowID, tabID: tabID
              ), revalidatedActorSnapshot == actorSnapshot,
              runRoutingAuthorityGenerationByRunID[runID] == routingAuthorityGeneration,
              revalidatedActorSnapshot.connectionLifecycleGeneration == connectionLifecycleGeneration
        else { return nil }

        return AgentSessionLinkRunCatalogRouteToken(
            runID: runID, observerEndpoint: candidate.endpoint, connectionID: connectionID,
            routingAuthorityGeneration: routingAuthorityGeneration,
            connectionLifecycleGeneration: connectionLifecycleGeneration
        )
    }

    /// Bounded wait for the exact server-owned route of one run.
    ///
    /// Re-runs the strict `authoritativeRunCatalogRouteToken` query until it yields a token, the
    /// timeout elapses, or the calling task is cancelled; it never builds a token any other way.
    /// Used only for a provider process the caller has just launched, whose RepoPrompt MCP child may
    /// not yet have connected, passed the PID gate and admission, and committed its run mapping.
    ///
    /// This deliberately waits on route authority, never on tool-catalog freshness or the weaker
    /// `MCPRoutingWaiter` routed flag: a stale catalog is a discovery fact and must not delay or
    /// refuse a send (see `docs/architecture/agent-session-oversight-auto-wake.md`).
    ///
    /// Wakes on the per-run route-change pulse (route commit, run mapping, cleanup/revoke) and polls
    /// every `runRouteChangePollInterval` as a backstop for mapping changes that do not pulse.
    func awaitAuthoritativeRunCatalogRouteToken(
        runID: UUID,
        windowID: Int,
        tabID: UUID,
        timeout: TimeInterval
    ) async -> AgentSessionLinkRunCatalogRouteToken? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(max(0, timeout) * 1000)))
        while !Task.isCancelled {
            // Sampled before the query so a pulse fired while it is suspended is never lost.
            let generation = runRouteChangeGenerationByRunID[runID, default: 0]
            if let token = await authoritativeRunCatalogRouteToken(
                runID: runID,
                windowID: windowID,
                tabID: tabID
            ) {
                return token
            }
            let now = ContinuousClock.now
            guard now < deadline, !Task.isCancelled else { return nil }
            await awaitRunRouteChange(
                runID: runID,
                after: generation,
                until: min(deadline, now.advanced(by: Self.runRouteChangePollInterval))
            )
        }
        return nil
    }

    private static let runRouteChangePollInterval: Duration = .milliseconds(50)

    /// Parks until this run's route-change pulse, `wakeAt`, or cancellation, whichever comes first.
    private func awaitRunRouteChange(
        runID: UUID,
        after generation: UInt64,
        until wakeAt: ContinuousClock.Instant
    ) async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled,
                      runRouteChangeGenerationByRunID[runID, default: 0] == generation
                else {
                    continuation.resume()
                    return
                }
                runRouteChangeWaitersByRunID[runID, default: [:]][waiterID] = continuation
                Task { [weak self] in
                    try? await Task.sleep(until: wakeAt, clock: .continuous)
                    await self?.resumeRunRouteChangeWaiter(runID: runID, waiterID: waiterID)
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.resumeRunRouteChangeWaiter(runID: runID, waiterID: waiterID)
            }
        }
    }

    private func resumeRunRouteChangeWaiter(runID: UUID, waiterID: UUID) {
        guard let continuation = runRouteChangeWaitersByRunID[runID]?.removeValue(forKey: waiterID) else { return }
        if runRouteChangeWaitersByRunID[runID]?.isEmpty == true {
            runRouteChangeWaitersByRunID.removeValue(forKey: runID)
        }
        continuation.resume()
    }

    /// Wakes every route waiter for one run so it re-runs the strict token query. A hint only.
    func signalRunRouteChanged(runID: UUID) {
        runRouteChangeGenerationByRunID[runID, default: 0] &+= 1
        guard let waiters = runRouteChangeWaitersByRunID.removeValue(forKey: runID) else { return }
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    /// Pulse entry point for MainActor run-mapping writers (`MCPServerViewModel`).
    nonisolated static func noteRunRouteChanged(runID: UUID) {
        Task { await ServerNetworkManager.shared.signalRunRouteChanged(runID: runID) }
    }
}
