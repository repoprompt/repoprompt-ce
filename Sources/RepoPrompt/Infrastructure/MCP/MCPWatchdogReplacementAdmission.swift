import Foundation

/// The execution watchdog severs a transport to contain one unresponsive call, not to end its
/// run. The provider then launches a new helper with a new PID and session token. That helper can
/// never satisfy a same-helper reconnect, so without a policy of its own it joined unbound and
/// every later tool call failed for lack of a tab context.
///
/// This issues that policy. The ordinary pending-policy transaction still reserves, commits and
/// consumes it once. Unlike a launch policy it is recovery for a run that was already admitted:
/// it always requires verified ancestry, since its ticket was spent at launch, it lapses with
/// its exact registration, and it never holds up a same-name client that it does not match.
enum MCPWatchdogReplacementAdmission {
    /// Long enough for a provider to notice the closed pipe and relaunch, short enough that a
    /// provider which never reconnects does not hold same-name clients at the ownership gate.
    static let lifetime: TimeInterval = 30

    static func queue(for connectionID: UUID, in manager: isolated ServerNetworkManager) {
        guard let clientName = manager.clientIdentifier(forConnection: connectionID),
              let runID = manager.runIDByConnectionID[connectionID],
              manager.admittedPolicyRunIDs.contains(runID),
              let state = manager.runPolicyStateByRunID[runID], state.purpose == .agentModeRun,
              let receipt = state.cleanupReceipt, isCurrent(receipt, in: manager),
              manager.runCleanupOwnershipByConnectionID[connectionID]?.policyID == receipt.policyID,
              // Without a registered provider process there is no ancestry to verify. Fail closed.
              !manager.expectedAgentPIDs(for: clientName).isDisjoint(with: manager.expectedAgentPIDs(for: clientName, runID: runID))
        else { return }
        manager.pruneExpiredPolicies(for: clientName)
        let key = ServerNetworkManager.clientStorageKey(clientName)
        var queue = manager.pendingPoliciesByClient[key] ?? []
        // A bootstrap already in progress for this run keeps its own reservation or lifetime.
        guard !queue.contains(where: {
            $0.runID == runID && ($0.reservationConnectionID != nil || $0.prunesOnlyAfterSettlement)
        }) else { return }
        queue.removeAll { $0.runID == runID }
        var policy = receipt.reconnectPolicy(
            state: state, oneShot: true, reason: "execution watchdog replacement", createdAt: Date(), ttl: lifetime
        )
        policy.isWatchdogReplacement = true
        queue.append(policy)
        manager.pendingPoliciesByClient[key] = queue
    }

    /// A launch ticket is spent and a handshake PID may be supplied by the client. Only a
    /// kernel-observed helper can prove descent from a provider still registered for both keys.
    static func hasLiveAncestry(
        _ runID: UUID?, client: String, observedPID: Int?, in manager: isolated ServerNetworkManager
    ) -> Bool {
        guard let runID, let observedPID, let pid = pid_t(exactly: observedPID), pid > 1 else { return false }
        let providers = manager.expectedAgentPIDs(for: client)
            .intersection(manager.expectedAgentPIDs(for: client, runID: runID))
        return !providers.isEmpty && manager.isAncestor(expectedPIDs: providers, ofPid: pid)
    }

    static func acceptsPeer(
        _ policy: ServerNetworkManager.ClientConnectionPolicy, client: String,
        observedPID: Int?, in manager: isolated ServerNetworkManager
    ) -> Bool {
        guard policy.isWatchdogReplacement else { return true }
        return isCurrent(policy, in: manager)
            && hasLiveAncestry(policy.runID, client: client, observedPID: observedPID, in: manager)
    }

    /// A run ID can be registered again, even for another window, while a replacement is queued.
    /// Every selection prunes through this check, so a retired registration cannot be installed.
    static func isCurrent(
        _ policy: ServerNetworkManager.ClientConnectionPolicy, in manager: isolated ServerNetworkManager
    ) -> Bool {
        guard policy.isWatchdogReplacement else { return true }
        return policy.cleanupReceipt.map { isCurrent($0, in: manager) } ?? false
    }

    private static func isCurrent(
        _ receipt: MCPRunRoutingCleanupReceipt, in manager: isolated ServerNetworkManager
    ) -> Bool {
        manager.ownsRunRegistration(receipt)
            && manager.runRoutingAuthorityGenerationByRunID[receipt.runID] == receipt.routingAuthorityGeneration
            && manager.revocationFenceGenerationByRunID[receipt.runID] != receipt.routingAuthorityGeneration
    }
}

extension MCPRunRoutingCleanupReceipt {
    /// Re-admits a connection to this exact registration under the run's current restrictions.
    /// It keeps the registration's identity, so its cleanup owns the policy too.
    func reconnectPolicy(
        state: ServerNetworkManager.RunConnectionPolicyState, oneShot: Bool, reason: String,
        createdAt: Date, ttl: TimeInterval
    ) -> ServerNetworkManager.ClientConnectionPolicy {
        .init(
            id: policyID, windowID: state.windowID, restrictedTools: state.restrictedTools,
            oneShot: oneShot, reason: reason, createdAt: createdAt, ttl: ttl,
            prunesOnlyAfterSettlement: !oneShot, tabID: state.tabID, runID: runID,
            additionalTools: state.additionalTools, purpose: state.purpose, taskLabelKind: state.taskLabelKind,
            allowsAgentExternalControlTools: state.allowsAgentExternalControlTools,
            requiresExpectedAgentPID: true, runBindingTicket: runBindingTicket, cleanupReceipt: self
        )
    }
}
