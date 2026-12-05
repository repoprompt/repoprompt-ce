import RepoPromptMCPServer
import RepoPromptSettingsCore

// MARK: - Connection Management Components

import Combine
import CryptoKit
import Darwin
import Dispatch
import Foundation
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

#if DEBUG
    extension ServerNetworkManager {
        func debugSuspendNextPendingPolicyObservation() {
            debugShouldSuspendNextPendingPolicyObservation = true
        }

        func debugIsPendingPolicyObservationSuspended() -> Bool {
            debugPendingPolicyObservationIsSuspended
        }

        func debugResumePendingPolicyObservation() {
            debugShouldSuspendNextPendingPolicyObservation = false
            debugPendingPolicyObservationIsSuspended = false
            let waiters = debugPendingPolicyObservationResumeWaiters
            debugPendingPolicyObservationResumeWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func debugSuspendNextPendingPolicyRouteInstallation() {
            debugShouldSuspendNextPendingPolicyRouteInstallation = true
        }

        func debugIsPendingPolicyRouteInstallationSuspended() -> Bool {
            debugPendingPolicyRouteInstallationIsSuspended
        }

        func debugResumePendingPolicyRouteInstallation() {
            debugShouldSuspendNextPendingPolicyRouteInstallation = false
            debugPendingPolicyRouteInstallationIsSuspended = false
            let waiters = debugPendingPolicyRouteInstallationResumeWaiters
            debugPendingPolicyRouteInstallationResumeWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func debugInvalidatePendingPolicyApplication(connectionID: UUID) {
            pendingConnections.removeValue(forKey: connectionID)
        }

        func debugSupersedePendingPolicyApplicationOwnership(connectionID: UUID, runID: UUID) {
            let applicationID = UUID()
            pendingPolicyApplicationIDByConnectionID[connectionID] = applicationID
            pendingPolicyApplicationIDByRunID[runID] = applicationID
        }

        func debugSuspendNextPendingPolicyCommit() {
            debugShouldSuspendNextPendingPolicyCommit = true
        }

        func debugIsPendingPolicyCommitSuspended() -> Bool {
            debugPendingPolicyCommitIsSuspended
        }

        func debugResumePendingPolicyCommit() {
            debugShouldSuspendNextPendingPolicyCommit = false
            debugPendingPolicyCommitIsSuspended = false
            let waiters = debugPendingPolicyCommitResumeWaiters
            debugPendingPolicyCommitResumeWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func debugSuspendNextConfirmOrFence() {
            debugShouldSuspendNextConfirmOrFence = true
        }

        func debugIsConfirmOrFenceSuspended() -> Bool {
            debugConfirmOrFenceIsSuspended
        }

        func debugResumeConfirmOrFence() {
            debugShouldSuspendNextConfirmOrFence = false
            debugConfirmOrFenceIsSuspended = false
            let waiters = debugConfirmOrFenceResumeWaiters
            debugConfirmOrFenceResumeWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func debugSuspendNextConfirmOrFenceBeforeRevocation() {
            debugShouldSuspendNextConfirmOrFenceBeforeRevocation = true
        }

        func debugIsConfirmOrFenceBeforeRevocationSuspended() -> Bool {
            debugConfirmOrFenceBeforeRevocationIsSuspended
        }

        func debugResumeConfirmOrFenceBeforeRevocation() {
            debugShouldSuspendNextConfirmOrFenceBeforeRevocation = false
            debugConfirmOrFenceBeforeRevocationIsSuspended = false
            let waiters = debugConfirmOrFenceBeforeRevocationResumeWaiters
            debugConfirmOrFenceBeforeRevocationResumeWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func debugSuspendNextRunCatalogPublicationBeforeMainActor() {
            debugShouldSuspendNextRunCatalogPublicationBeforeMainActor = true
        }

        func debugIsRunCatalogPublicationBeforeMainActorSuspended() -> Bool {
            debugRunCatalogPublicationBeforeMainActorIsSuspended
        }

        func debugResumeRunCatalogPublicationBeforeMainActor() {
            debugShouldSuspendNextRunCatalogPublicationBeforeMainActor = false
            debugRunCatalogPublicationBeforeMainActorIsSuspended = false
            let waiters = debugRunCatalogPublicationBeforeMainActorResumeWaiters
            debugRunCatalogPublicationBeforeMainActorResumeWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func debugSuspendPendingPolicyObservationIfNeeded() async {
            guard debugShouldSuspendNextPendingPolicyObservation else { return }
            debugShouldSuspendNextPendingPolicyObservation = false
            debugPendingPolicyObservationIsSuspended = true
            await withCheckedContinuation { continuation in
                debugPendingPolicyObservationResumeWaiters.append(continuation)
            }
            debugPendingPolicyObservationIsSuspended = false
        }

        func debugSuspendPendingPolicyRouteInstallationIfNeeded() async {
            guard debugShouldSuspendNextPendingPolicyRouteInstallation else { return }
            debugShouldSuspendNextPendingPolicyRouteInstallation = false
            debugPendingPolicyRouteInstallationIsSuspended = true
            await withCheckedContinuation { continuation in
                debugPendingPolicyRouteInstallationResumeWaiters.append(continuation)
            }
            debugPendingPolicyRouteInstallationIsSuspended = false
        }

        func debugSuspendPendingPolicyCommitIfNeeded() async {
            guard debugShouldSuspendNextPendingPolicyCommit else { return }
            debugShouldSuspendNextPendingPolicyCommit = false
            debugPendingPolicyCommitIsSuspended = true
            await withCheckedContinuation { continuation in
                debugPendingPolicyCommitResumeWaiters.append(continuation)
            }
            debugPendingPolicyCommitIsSuspended = false
        }

        func debugSuspendConfirmOrFenceIfNeeded() async {
            guard debugShouldSuspendNextConfirmOrFence else { return }
            debugShouldSuspendNextConfirmOrFence = false
            debugConfirmOrFenceIsSuspended = true
            await withCheckedContinuation { continuation in
                debugConfirmOrFenceResumeWaiters.append(continuation)
            }
            debugConfirmOrFenceIsSuspended = false
        }

        func debugSuspendConfirmOrFenceBeforeRevocationIfNeeded() async {
            guard debugShouldSuspendNextConfirmOrFenceBeforeRevocation else { return }
            debugShouldSuspendNextConfirmOrFenceBeforeRevocation = false
            debugConfirmOrFenceBeforeRevocationIsSuspended = true
            await withCheckedContinuation { continuation in
                debugConfirmOrFenceBeforeRevocationResumeWaiters.append(continuation)
            }
            debugConfirmOrFenceBeforeRevocationIsSuspended = false
        }

        func debugSuspendRunCatalogPublicationBeforeMainActorIfRequested() async {
            guard debugShouldSuspendNextRunCatalogPublicationBeforeMainActor else { return }
            debugShouldSuspendNextRunCatalogPublicationBeforeMainActor = false
            debugRunCatalogPublicationBeforeMainActorIsSuspended = true
            await withCheckedContinuation { continuation in
                debugRunCatalogPublicationBeforeMainActorResumeWaiters.append(continuation)
            }
            debugRunCatalogPublicationBeforeMainActorIsSuspended = false
        }

        func debugPendingPolicyReplacementScheduleCount(
            existing: UUID,
            replacement: UUID,
            runID: UUID
        ) -> Int {
            debugPendingPolicyReplacementSchedules.count {
                $0.existing == existing && $0.replacement == replacement && $0.runID == runID
            }
        }

        func debugClearPendingPolicyReplacementSchedules() {
            debugPendingPolicyReplacementSchedules.removeAll()
        }

        func debugPendingPolicySnapshot(for clientName: String) -> [(windowID: Int, tabID: UUID?, runID: UUID?, oneShot: Bool, purpose: MCPRunPurpose)] {
            pruneExpiredPolicies(for: clientName)
            let keys = matchingClientKeys(for: clientName, in: Array(pendingPoliciesByClient.keys))
            let queue = keys.flatMap { pendingPoliciesByClient[$0] ?? [] }.sorted { $0.createdAt < $1.createdAt }
            return queue.map {
                (
                    windowID: $0.windowID,
                    tabID: $0.tabID,
                    runID: $0.runID,
                    oneShot: $0.oneShot,
                    purpose: $0.purpose
                )
            }
        }

        func debugApplyPendingPolicy(
            clientName: String,
            connectionID: UUID,
            clientPid: Int? = nil,
            bootstrapClientName: String? = nil,
            sessionKey: String? = nil,
            pidGateTimeout: TimeInterval = 0.25,
            requireRunRouting: Bool = true,
            expectedLifecycleGeneration: UInt64? = nil
        ) async -> (restrictedTools: Set<String>, additionalTools: Set<String>, purpose: MCPRunPurpose, windowID: Int?, outcome: String, runID: UUID?) {
            pendingConnections[connectionID] = clientName
            if let sessionKey {
                capabilityTokenByConnection[connectionID] = sessionKey
            }
            let outcome = await applyPendingPolicyIfAvailable(
                clientName: clientName,
                connectionID: connectionID,
                clientPid: clientPid,
                bootstrapClientName: bootstrapClientName,
                pidGateTimeout: pidGateTimeout,
                requireRunRouting: requireRunRouting,
                expectedLifecycleGeneration: expectedLifecycleGeneration
            )
            let state = debugConnectionPolicyState(for: connectionID)
            let outcomeDescription: String
            let outcomeRunID: UUID?
            switch outcome {
            case let .applied(runID):
                outcomeDescription = "applied"
                outcomeRunID = runID
            case .fallback:
                outcomeDescription = "fallback"
                outcomeRunID = nil
            case let .rejected(runID, reason):
                outcomeDescription = "rejected:\(reason)"
                outcomeRunID = runID
            }
            return (
                restrictedTools: state.restrictedTools,
                additionalTools: state.additionalTools,
                purpose: state.purpose,
                windowID: state.windowID,
                outcome: outcomeDescription,
                runID: outcomeRunID
            )
        }

        func debugBootstrapPolicyAdmissionStatus(
            bootstrapClientName: String?,
            connectionID: UUID,
            sessionKey: String? = nil,
            clientPid: Int,
            isReplacementForSession: Bool = false,
            timeout: TimeInterval = 0.05
        ) async -> String {
            let readiness = await awaitAgentBootstrapPolicyBeforeAcceptIfNeeded(
                bootstrapClientName: bootstrapClientName,
                connectionID: connectionID,
                sessionKey: sessionKey,
                clientPid: clientPid,
                isReplacementForSession: isReplacementForSession,
                timeout: timeout
            )
            switch readiness {
            case .notRequired:
                return "notRequired"
            case .ready:
                return "ready"
            case .timedOut:
                return "timedOut"
            }
        }

        func debugAgentPolicyAdmissionStatus(
            clientName: String,
            bootstrapClientName: String? = nil,
            connectionID: UUID,
            sessionKey: String? = nil,
            clientPid: Int,
            timeout: TimeInterval = 0.05
        ) async -> String {
            let readiness = await awaitAgentPolicyAdmissionIfNeeded(
                clientName: clientName,
                bootstrapClientName: bootstrapClientName,
                connectionID: connectionID,
                sessionKey: sessionKey,
                clientPid: clientPid,
                timeout: timeout
            )
            switch readiness {
            case .notRequired:
                return "notRequired"
            case .ready:
                return "ready"
            case .timedOut:
                return "timedOut"
            }
        }

        func debugExpectedAgentPIDs(for clientName: String, runID: UUID? = nil) -> Set<pid_t> {
            expectedAgentPIDs(for: clientName, runID: runID)
        }

        func debugRunPolicyState(for runID: UUID) -> (windowID: Int, workspaceID: UUID?, restrictedTools: Set<String>, additionalTools: Set<String>?, purpose: MCPRunPurpose)? {
            guard let cached = runPolicyStateByRunID[runID] else { return nil }
            return (
                windowID: cached.windowID,
                workspaceID: cached.workspaceID,
                restrictedTools: cached.restrictedTools,
                additionalTools: cached.additionalTools,
                purpose: cached.purpose
            )
        }

        func debugSeedRunPolicyState(
            runID: UUID,
            windowID: Int = 1,
            workspaceID: UUID? = nil,
            tabID: UUID? = nil,
            restrictedTools: Set<String>,
            additionalTools: Set<String>?,
            purpose: MCPRunPurpose,
            taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
            allowsAgentExternalControlTools: Bool = false,
            updatedAt: Date = Date()
        ) {
            seedRunPolicyState(
                runID: runID,
                windowID: windowID,
                workspaceID: workspaceID,
                tabID: tabID,
                restrictedTools: restrictedTools,
                additionalTools: additionalTools,
                purpose: purpose,
                taskLabelKind: taskLabelKind,
                allowsAgentExternalControlTools: allowsAgentExternalControlTools,
                updatedAt: updatedAt
            )
        }

        func debugConnectionPolicyState(for connectionID: UUID) -> (restrictedTools: Set<String>, additionalTools: Set<String>, purpose: MCPRunPurpose, windowID: Int?) {
            (
                restrictedTools: restrictedToolsByConnection[connectionID] ?? [],
                additionalTools: additionalToolsByConnection[connectionID] ?? [],
                purpose: runPurposeByConnection[connectionID] ?? .unknown,
                windowID: presentationWindowByConnection[connectionID]
            )
        }

        func debugValidateOwnedRouteDispatch(connectionID: UUID, routeID: Int, handle: MCPDomainToolRegistrationHandle, ownerIdentity: ObjectIdentifier) async -> Bool {
            guard let resolution = connectionCallLimiterResolution(for: connectionID),
                  let identity = await captureWindowToolDispatchIdentity(windowID: routeID, catalogRegistrationHandle: handle)
            else { return false }
            let authorization = toolDispatchAuthorization(connectionID: connectionID, resolution: resolution, windowIdentity: identity, policyAdmissionToken: nil)
            return await Self.currentConnectionIDTaskLocal.withValue(connectionID) {
                await validateToolDispatchAuthorization(authorization, expectedWindowID: routeID, expectedServerViewModelIdentity: ownerIdentity)
            }
        }

        func debugCachedRunID(for connectionID: UUID) -> UUID? {
            runIDByConnectionID[connectionID]
        }

        func debugSeedConnectionRunRouting(
            connectionID: UUID,
            runID: UUID,
            purpose: MCPRunPurpose = .unknown,
            windowID: Int? = nil,
            registration: MCPRunRoutingCleanupReceipt? = nil
        ) {
            setConnectionRunID(runID, for: connectionID)
            runCleanupOwnershipByConnectionID[connectionID] = registration?.mappingOwnership
            if purpose != .unknown || runPurposeByConnection[connectionID] == nil {
                setConnectionRunPurpose(purpose, for: connectionID)
            }
            if let windowID {
                presentationWindowByConnection[connectionID] = windowID
                presentationWindowByRun[runID] = windowID
            }
        }

        func debugRestorePersistedAgentModePolicy(
            clientName: String,
            connectionID: UUID,
            windowID: Int,
            runID: UUID?,
            runPurpose _: MCPRunPurpose?
        ) async -> (didRestore: Bool, restrictedTools: Set<String>, additionalTools: Set<String>, purpose: MCPRunPurpose, cachedPolicyPurpose: MCPRunPurpose?) {
            setConnectionWindowMapping(connectionID, windowID: windowID)
            let cachedPurpose = runID.flatMap { runPolicyStateByRunID[$0]?.purpose }
            let didRestore: Bool
            if let runID,
               runPolicyStateByRunID[runID] != nil,
               shouldAllowPersistedAgentModeRestore(clientName: clientName, purpose: cachedPurpose ?? .unknown)
            {
                updateLiveRunAffinity(
                    clientName: clientName,
                    sessionKey: capabilityTokenByConnection[connectionID],
                    runID: runID,
                    windowID: windowID,
                    purpose: cachedPurpose
                )
                didRestore = await mapConnectionToRunID(connectionID, runID: runID, windowID: windowID)
            } else {
                didRestore = false
            }
            let state = debugConnectionPolicyState(for: connectionID)
            return (
                didRestore: didRestore,
                restrictedTools: state.restrictedTools,
                additionalTools: state.additionalTools,
                purpose: state.purpose,
                cachedPolicyPurpose: cachedPurpose
            )
        }

        func debugEffectivePolicyState(for connectionID: UUID) -> (restrictedTools: Set<String>, additionalTools: Set<String>, purpose: MCPRunPurpose, taskLabelKind: AgentModelCatalog.TaskLabelKind?) {
            let policy = effectivePolicyState(for: connectionID)
            return (
                restrictedTools: policy.restricted,
                additionalTools: policy.additional,
                purpose: policy.purpose,
                taskLabelKind: policy.taskLabelKind
            )
        }

        func debugCanRestoreLiveRunAffinity(hasCachedPolicy: Bool) -> Bool {
            let runID = UUID()
            if hasCachedPolicy {
                seedRunPolicyState(
                    runID: runID,
                    windowID: 1,
                    workspaceID: nil,
                    tabID: nil,
                    restrictedTools: [],
                    additionalTools: nil,
                    purpose: .agentModeRun,
                    updatedAt: Date()
                )
            }
            let canRestore = runPolicyStateByRunID[runID] != nil
            runPolicyStateByRunID.removeValue(forKey: runID)
            return canRestore
        }

        #if DEBUG
            private nonisolated func debugDateMilliseconds(_ date: Date) -> Int {
                Int((date.timeIntervalSince1970 * 1000).rounded())
            }

            private nonisolated func debugConnectionStateString(_ state: ConnectionStateSnapshot) -> String {
                switch state {
                case .connecting: "connecting"
                case .ready: "ready"
                case .failed: "failed"
                case .cancelled: "cancelled"
                }
            }

            private nonisolated func debugBindingKindString(_ kind: MCPServerViewModel.ConnectionBindingSnapshot.BindingKind) -> String {
                switch kind {
                case .tabContext: "tab_context"
                case .unbound: "unbound"
                }
            }

            func debugSessionFingerprint(forToken token: String?) -> String? {
                MCPTerminalFingerprint.session(token)?.description
            }

            func debugSessionFingerprint(forConnection connectionID: UUID) -> String? {
                debugSessionFingerprint(forToken: sessionToken(for: connectionID))
            }

            func debugNormalizedClientID(for clientName: String?) -> String? {
                guard let clientName, !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return Self.clientStorageKey(clientName)
            }

            private nonisolated static func debugSanitizedRunRoutingFields(_ fields: [String: String]) -> [String: String] {
                let sensitiveKeyFragments = [
                    "auth", "bearer", "credential", "environment", "password", "prompt", "secret",
                    "sessiontoken", "session_token", "token", "transcript"
                ]
                let sensitiveValueFragments = [
                    "authorization:", "proxy-authorization:", "bearer ", "api-key", "api_key",
                    "apikey", "credential", "password", "private_key", "secret", "session_token",
                    "sessiontoken", "token="
                ]
                return fields.sorted { $0.key < $1.key }.prefix(32).reduce(into: [:]) { result, entry in
                    let normalizedKey = entry.key.lowercased().replacingOccurrences(of: "-", with: "_")
                    let normalizedValue = entry.value.lowercased()
                    let isSensitiveKey = sensitiveKeyFragments.contains { normalizedKey.contains($0) }
                        || normalizedKey == "api_key"
                        || normalizedKey.hasSuffix("_api_key")
                        || normalizedKey == "private_key"
                        || normalizedKey.hasSuffix("_private_key")
                    let valueComponents = normalizedValue.split { $0.isWhitespace || $0 == "|" }
                    let containsSensitiveValue = sensitiveValueFragments.contains { fragment in
                        if fragment.contains(" ") {
                            return normalizedValue.contains(fragment)
                        }
                        return valueComponents.contains { component in
                            component.contains(fragment) && !component.contains("<redacted>")
                        }
                    }
                    let value = isSensitiveKey || containsSensitiveValue
                        ? "<redacted>"
                        : String(entry.value.prefix(512))
                    result[String(entry.key.prefix(64))] = value
                }
            }

            func debugRecordRunRoutingEvent(
                runID: UUID,
                event: String,
                connectionID: UUID? = nil,
                fields: [String: String] = [:]
            ) {
                debugRunRoutingHistorySeq &+= 1
                debugRunRoutingHistory.append(DebugRunRoutingEvent(
                    seq: debugRunRoutingHistorySeq,
                    timestamp: Date(),
                    runID: runID,
                    event: String(event.prefix(96)),
                    connectionID: connectionID,
                    fields: Self.debugSanitizedRunRoutingFields(fields)
                ))
                if debugRunRoutingHistory.count > debugRunRoutingHistoryLimit {
                    let overflow = debugRunRoutingHistory.count - debugRunRoutingHistoryLimit
                    debugRunRoutingHistory.removeFirst(overflow)
                    debugRunRoutingHistoryDroppedCount += overflow
                }
            }

            private func debugRunRoutingHistoryObject(_ event: DebugRunRoutingEvent) -> [String: Any] {
                [
                    "seq": Int(event.seq),
                    "timestamp_ms": debugDateMilliseconds(event.timestamp),
                    "run_id": event.runID.uuidString,
                    "event": event.event,
                    "connection_id": event.connectionID?.uuidString ?? NSNull(),
                    "fields": event.fields
                ]
            }

            func debugRunRoutingHistoryPayload(runID: UUID, limit: Int) -> [String: Any] {
                debugRunRoutingHistoryPayload(runID: Optional(runID), limit: limit)
            }

            func debugRunRoutingHistoryPayload(runID: UUID?, limit: Int) -> [String: Any] {
                let matching = runID.map { requestedRunID in
                    debugRunRoutingHistory.filter { $0.runID == requestedRunID }
                } ?? debugRunRoutingHistory
                let events = Array(matching.suffix(limit))
                return [
                    "ok": true,
                    "op": "run_routing_history",
                    "run_id": runID?.uuidString ?? NSNull(),
                    "events": events.map(debugRunRoutingHistoryObject),
                    "oldest_available_seq": debugRunRoutingHistory.first.map { Int($0.seq) } ?? NSNull(),
                    "latest_seq": debugRunRoutingHistory.last.map { Int($0.seq) } ?? NSNull(),
                    "dropped_event_count": debugRunRoutingHistoryDroppedCount,
                    "history_capacity": debugRunRoutingHistoryLimit
                ]
            }

            func debugClearRunRoutingHistoryForTesting() {
                debugRunRoutingHistory.removeAll()
                debugRunRoutingHistorySeq = 0
                debugRunRoutingHistoryDroppedCount = 0
            }

            func debugRecordConnectionEvent(
                _ event: String,
                connectionID: UUID? = nil,
                restartID: UUID? = nil,
                reason: String? = nil,
                state: String? = nil,
                clientName overrideClientName: String? = nil,
                sessionToken overrideSessionToken: String? = nil,
                windowID overrideWindowID: Int? = nil,
                transportIngress: MCPTransportIngressSnapshot? = nil
            ) {
                debugConnectionHistorySeq &+= 1
                let resolvedClientName = overrideClientName ?? connectionID.flatMap { clientIdentifier(forConnection: $0) }
                let resolvedSessionToken = overrideSessionToken ?? connectionID.flatMap { sessionToken(for: $0) }
                let resolvedState: String? = state
                let entry = DebugConnectionEvent(
                    seq: debugConnectionHistorySeq,
                    timestamp: Date(),
                    event: event,
                    restartID: restartID,
                    connectionID: connectionID,
                    clientName: resolvedClientName,
                    normalizedClientID: debugNormalizedClientID(for: resolvedClientName),
                    sessionFingerprint: debugSessionFingerprint(forToken: resolvedSessionToken),
                    windowID: overrideWindowID ?? connectionID.flatMap { presentationWindowByConnection[$0] },
                    state: resolvedState,
                    reason: reason,
                    transportIngress: transportIngress
                )
                debugConnectionHistory.append(entry)
                if debugConnectionHistory.count > debugConnectionHistoryLimit {
                    debugConnectionHistory.removeFirst(debugConnectionHistory.count - debugConnectionHistoryLimit)
                }
            }

            private nonisolated func debugTransportIngressObject(
                _ snapshot: MCPTransportIngressSnapshot
            ) -> [String: Any] {
                [
                    "receive_capacity": snapshot.receiveBufferCapacity,
                    "accepted_frames": snapshot.acceptedFrameCount,
                    "dropped_frames": snapshot.droppedFrameCount,
                    "receive_high_water_mark": snapshot.receiveBufferHighWaterMark,
                    "terminal": snapshot.isTerminal,
                    "terminal_cause": snapshot.terminalCause?.rawValue ?? NSNull()
                ]
            }

            private func debugHistoryObject(_ event: DebugConnectionEvent) -> [String: Any] {
                [
                    "seq": Int(event.seq),
                    "timestamp_ms": debugDateMilliseconds(event.timestamp),
                    "event": event.event,
                    "restart_id": event.restartID?.uuidString ?? NSNull(),
                    "connection_id": event.connectionID?.uuidString ?? NSNull(),
                    "client_name": event.clientName ?? NSNull(),
                    "normalized_client_id": event.normalizedClientID ?? NSNull(),
                    "session_key_present": event.sessionFingerprint != nil,
                    "session_fingerprint": event.sessionFingerprint ?? NSNull(),
                    "window_id": event.windowID ?? NSNull(),
                    "state": event.state ?? NSNull(),
                    "reason": event.reason ?? NSNull(),
                    "transport_ingress": event.transportIngress.map(debugTransportIngressObject) ?? NSNull()
                ]
            }

            private func debugConnectionObject(for entry: ConnectionDashboardEntry) -> [String: Any] {
                let identity = identityContext(for: entry.id)
                let clientName = identity?.clientName ?? clientIdentifier(forConnection: entry.id) ?? (entry.clientName.isEmpty ? nil : entry.clientName)
                let fingerprint = debugSessionFingerprint(forToken: entry.sessionKey)
                return [
                    "id": entry.id.uuidString,
                    "client_name": clientName ?? NSNull(),
                    "normalized_client_id": debugNormalizedClientID(for: clientName) ?? NSNull(),
                    "session_key_present": entry.sessionKey != nil,
                    "session_fingerprint": fingerprint ?? NSNull(),
                    "window_id": entry.windowID ?? NSNull(),
                    "state": entry.state.rawValue,
                    "transport": entry.transport.rawValue,
                    "created_at_ms": debugDateMilliseconds(entry.createdAt),
                    "last_tool_call_at_ms": entry.lastToolCallAt.map(debugDateMilliseconds) ?? NSNull(),
                    "total_tool_calls": entry.totalToolCalls,
                    "idle_seconds": entry.idleSeconds ?? NSNull(),
                    "has_in_flight_calls": entry.hasInFlightCalls,
                    "active_tool_name": entry.activeToolName ?? NSNull(),
                    "identity": [
                        "client_name": identity?.clientName ?? NSNull(),
                        "source": identity?.source.rawValue ?? "unknown",
                        "has_handshake": identity?.hasHandshake ?? false,
                        "session_key_present": identity?.capabilityToken != nil,
                        "session_fingerprint": debugSessionFingerprint(forToken: identity?.capabilityToken) ?? NSNull()
                    ] as [String: Any]
                ]
            }

            @MainActor
            func debugBindingSnapshot(for connectionID: UUID, selectedWindowID: Int?) async -> MCPServerViewModel.ConnectionBindingSnapshot {
                let contexts = await Self.bindingSnapshots(for: connectionID).filter { $0.binding.bindingKind == .tabContext }
                let candidate = contexts.first { $0.binding.explicitlyBound && $0.binding.runID == nil }
                    ?? contexts.first { $0.binding.runID != nil }
                    ?? contexts.first
                if let candidate, let binding = await Self.resolvedBinding(candidate, for: connectionID) {
                    return binding
                }
                if let selectedWindowID,
                   let selectedWindow = WindowStatesManager.shared.allWindows.first(where: { $0.windowID == selectedWindowID })
                {
                    let workspace = selectedWindow.workspaceManager.activeWorkspace
                    return MCPServerViewModel.ConnectionBindingSnapshot(
                        windowID: selectedWindowID,
                        tabID: nil,
                        workspaceID: workspace?.id,
                        workspaceName: workspace?.isSystemWorkspace == true ? "Default (no workspace loaded)" : workspace?.name,
                        tabName: nil,
                        repoPaths: workspace.map { WorkspaceManagerViewModel.loadableRepoPaths(for: $0) } ?? [],
                        explicitlyBound: false,
                        runID: nil
                    )
                }
                return MCPServerViewModel.ConnectionBindingSnapshot(
                    windowID: nil,
                    tabID: nil,
                    workspaceID: nil,
                    workspaceName: nil,
                    tabName: nil,
                    repoPaths: [],
                    explicitlyBound: false,
                    runID: nil
                )
            }

            private func debugBindingObject(_ snapshot: MCPServerViewModel.ConnectionBindingSnapshot) -> [String: Any] {
                [
                    "binding_kind": debugBindingKindString(snapshot.bindingKind),
                    "window_id": snapshot.windowID ?? NSNull(),
                    "context_id": snapshot.tabID?.uuidString ?? NSNull(),
                    "workspace_id": snapshot.workspaceID?.uuidString ?? NSNull(),
                    "workspace_name": snapshot.workspaceName ?? NSNull(),
                    "tab_name": snapshot.tabName ?? NSNull(),
                    "repo_paths": snapshot.repoPaths,
                    "explicit": snapshot.explicitlyBound,
                    "run_scoped": snapshot.runID != nil,
                    "run_id": snapshot.runID?.uuidString ?? NSNull()
                ]
            }

            private func debugWindowObjects() async -> [[String: Any]] {
                await MainActor.run {
                    WindowStatesManager.shared.allWindows.map { window in
                        let workspace = window.workspaceManager.activeWorkspace
                        let activeTabID = window.promptManager.activeComposeTabID
                        let workspaceID: Any = workspace?.id.uuidString ?? NSNull()
                        let workspaceName: Any = if workspace?.isSystemWorkspace == true {
                            "Default (no workspace loaded)"
                        } else {
                            workspace?.name ?? NSNull()
                        }
                        let workspaceInstanceNumber: Any = workspace.flatMap {
                            window.workspaceInstanceNumber(for: $0.id)
                        } ?? NSNull()
                        let activeContextID: Any = activeTabID?.uuidString ?? NSNull()
                        let activeContextName: Any = activeTabID.flatMap { window.workspaceManager.composeTabName(with: $0) } ?? NSNull()
                        let repoPaths: [String] = workspace.map { WorkspaceManagerViewModel.loadableRepoPaths(for: $0) } ?? []
                        return [
                            "window_id": window.windowID,
                            "workspace_id": workspaceID,
                            "workspace_name": workspaceName,
                            "workspace_instance_number": workspaceInstanceNumber,
                            "active_context_id": activeContextID,
                            "active_context_name": activeContextName,
                            "repo_paths": repoPaths
                        ] as [String: Any]
                    }
                }
            }

            private func debugPersistedRecordObjects(clientNameFilter: String?, sessionFingerprint: String?) -> [[String: Any]] {
                let keys: [String] = if let clientNameFilter, !clientNameFilter.isEmpty {
                    matchingClientKeys(for: clientNameFilter, in: Array(routingState.records.keys))
                } else {
                    Array(routingState.records.keys).sorted()
                }
                return keys.flatMap { key in
                    (routingState.records[key] ?? []).compactMap { record -> [String: Any]? in
                        let fingerprint = debugSessionFingerprint(forToken: record.sessionKey)
                        if let sessionFingerprint, fingerprint != sessionFingerprint {
                            return nil
                        }
                        return [
                            "client_id": key,
                            "last_transport": record.lastTransport.rawValue,
                            "session_key_present": record.sessionKey != nil,
                            "session_fingerprint": fingerprint ?? NSNull(),
                            "last_window_id": record.lastWindowID ?? NSNull(),
                            "last_workspace_id": record.lastWorkspaceID?.uuidString ?? NSNull(),
                            "last_workspace_instance_number": record.lastWorkspaceInstanceNumber ?? NSNull(),
                            "last_connection_uuid": record.lastConnectionUUID?.uuidString ?? NSNull(),
                            "last_seen_at_ms": debugDateMilliseconds(record.lastSeenAt)
                        ]
                    }
                }
            }

            func debugBindingKind(for connectionID: UUID) async -> String {
                let snapshot = await debugBindingSnapshot(for: connectionID, selectedWindowID: presentationWindowByConnection[connectionID])
                return debugBindingKindString(snapshot.bindingKind)
            }

            private func debugLiveAffinityObject(clientName: String?, sessionKey: String?) -> [String: Any] {
                guard let clientName, let sessionKey else {
                    return ["present": false, "window_id": NSNull(), "run_id": NSNull(), "purpose": NSNull()]
                }
                let keys = matchingClientKeys(for: clientName, in: Array(liveRunAffinityByClientSession.keys))
                guard let key = keys.first,
                      let affinity = liveRunAffinityByClientSession[key]?[sessionKey]
                else {
                    return ["present": false, "window_id": NSNull(), "run_id": NSNull(), "purpose": NSNull()]
                }
                return [
                    "present": true,
                    "window_id": affinity.windowID,
                    "run_id": affinity.runID.uuidString,
                    "purpose": affinity.purpose.rawValue,
                    "last_seen_at_ms": debugDateMilliseconds(affinity.lastSeenAt)
                ]
            }

            func debugTransportIngressSnapshotPayload(
                currentConnectionID: UUID,
                requestedConnectionID: UUID?
            ) async -> [String: Any] {
                let targetID = requestedConnectionID ?? currentConnectionID
                if let connection = connections[targetID],
                   let snapshot = await connection.transportIngressSnapshot()
                {
                    return [
                        "ok": true,
                        "op": "transport_snapshot",
                        "current_connection_id": currentConnectionID.uuidString,
                        "requested_connection_id": targetID.uuidString,
                        "present": true,
                        "active": true,
                        "ingress": debugTransportIngressObject(snapshot)
                    ]
                }
                if let retained = debugRetainedTransportIngressByConnectionID[targetID] {
                    return [
                        "ok": true,
                        "op": "transport_snapshot",
                        "current_connection_id": currentConnectionID.uuidString,
                        "requested_connection_id": targetID.uuidString,
                        "present": true,
                        "active": false,
                        "client_name": retained.clientName ?? NSNull(),
                        "session_fingerprint": debugSessionFingerprint(forToken: retained.sessionToken) ?? NSNull(),
                        "ingress": debugTransportIngressObject(retained.snapshot)
                    ]
                }
                return [
                    "ok": true,
                    "op": "transport_snapshot",
                    "current_connection_id": currentConnectionID.uuidString,
                    "requested_connection_id": targetID.uuidString,
                    "present": false,
                    "active": false,
                    "ingress": NSNull()
                ]
            }

            func debugConnectionSnapshotPayload(
                currentConnectionID: UUID,
                requestedConnectionID: UUID?,
                includeHistory: Bool,
                historyLimit: Int
            ) async -> [String: Any] {
                let targetID = requestedConnectionID ?? currentConnectionID
                let snapshot = await dashboardSnapshot()
                let entry = snapshot.connections.first { $0.id == targetID }
                var payload: [String: Any] = [
                    "ok": true,
                    "op": "connection_snapshot",
                    "current_connection_id": currentConnectionID.uuidString,
                    "requested_connection_id": targetID.uuidString,
                    "connection": entry.map(debugConnectionObject) ?? NSNull(),
                    "missing": entry == nil
                ]
                if includeHistory {
                    payload["history"] = debugConnectionHistoryPayload(limit: historyLimit, clientName: nil, sessionFingerprint: nil, connectionID: targetID)["events"] ?? []
                }
                return payload
            }

            func debugRoutingSnapshotPayload(
                currentConnectionID: UUID,
                requestedConnectionID: UUID?,
                clientNameFilter: String?,
                includeRecords: Bool,
                includeWindows: Bool
            ) async -> [String: Any] {
                let targetID = requestedConnectionID ?? currentConnectionID
                let snapshot = await dashboardSnapshot()
                let entry = snapshot.connections.first { $0.id == targetID }
                let clientName = clientNameFilter ?? entry?.clientName ?? clientIdentifier(forConnection: targetID)
                let sessionKey = entry?.sessionKey ?? sessionToken(for: targetID)
                let fingerprint = debugSessionFingerprint(forToken: sessionKey)
                let selectedWindowID = entry?.windowID ?? presentationWindowByConnection[targetID]
                let binding = await debugBindingSnapshot(for: targetID, selectedWindowID: selectedWindowID)
                let liveAffinity = debugLiveAffinityObject(clientName: clientName, sessionKey: sessionKey)
                var payload: [String: Any] = [
                    "ok": true,
                    "op": "routing_snapshot",
                    "current_connection_id": currentConnectionID.uuidString,
                    "connection": entry.map(debugConnectionObject) ?? [
                        "id": targetID.uuidString,
                        "client_name": clientName ?? NSNull(),
                        "normalized_client_id": debugNormalizedClientID(for: clientName) ?? NSNull(),
                        "session_key_present": fingerprint != nil,
                        "session_fingerprint": fingerprint ?? NSNull(),
                        "selected_window_id": selectedWindowID ?? NSNull(),
                        "run_id": runIDByConnectionID[targetID]?.uuidString ?? NSNull(),
                        "purpose": runPurposeByConnection[targetID]?.rawValue ?? "unknown"
                    ] as [String: Any],
                    "binding": debugBindingObject(binding),
                    "live_affinity": liveAffinity
                ]
                if includeRecords {
                    payload["persisted_records"] = debugPersistedRecordObjects(clientNameFilter: clientName, sessionFingerprint: fingerprint)
                }
                if includeWindows {
                    payload["windows"] = await debugWindowObjects()
                }
                return payload
            }

            func debugConnectionHistoryPayload(limit: Int, clientName: String?, sessionFingerprint: String?, connectionID: UUID?) -> [String: Any] {
                var events = debugConnectionHistory
                if let connectionID {
                    events = events.filter { $0.connectionID == connectionID }
                }
                if let clientName, !clientName.isEmpty {
                    events = events.filter { event in
                        guard let eventClientName = event.clientName else { return false }
                        return MCPClientIdentity.matches(eventClientName, clientName)
                    }
                }
                if let sessionFingerprint, !sessionFingerprint.isEmpty {
                    events = events.filter { $0.sessionFingerprint == sessionFingerprint }
                }
                events = Array(events.suffix(limit))
                return [
                    "ok": true,
                    "op": "connection_history",
                    "events": events.map(debugHistoryObject)
                ]
            }

            func debugClearConnectionHistoryPayload() -> [String: Any] {
                let removed = debugConnectionHistory.count
                debugConnectionHistory.removeAll()
                debugRetainedTransportIngressByConnectionID.removeAll()
                debugRetainedTransportIngressOrder.removeAll()
                debugRecordedTransportTerminalConnectionIDs.removeAll()
                return [
                    "ok": true,
                    "op": "clear_connection_history",
                    "cleared": true,
                    "removed_count": removed
                ]
            }

            func debugWaitForReconnectPayload(
                currentConnectionID: UUID,
                clientName requestedClientName: String?,
                sessionFingerprint requestedFingerprint: String?,
                excludeConnectionIDs: Set<UUID>,
                timeoutMS: Int,
                pollMS: Int,
                requireReady: Bool
            ) async -> [String: Any] {
                let start = Date()
                let fallbackClientName = clientIdentifier(forConnection: currentConnectionID) ?? identityContext(for: currentConnectionID)?.clientName
                let clientName = requestedClientName ?? fallbackClientName
                let fingerprint = requestedFingerprint ?? debugSessionFingerprint(forConnection: currentConnectionID)
                guard let clientName, let fingerprint else {
                    return [
                        "ok": false,
                        "op": "wait_for_reconnect",
                        "code": "invalid_params",
                        "error": "client_name and session_fingerprint must be provided or resolvable from the current connection."
                    ]
                }

                let deadline = start.addingTimeInterval(Double(timeoutMS) / 1000.0)
                var found: ConnectionDashboardEntry?
                repeat {
                    let snapshot = await dashboardSnapshot()
                    found = snapshot.connections.first { entry in
                        guard !excludeConnectionIDs.contains(entry.id) else { return false }
                        guard MCPClientIdentity.matches(entry.clientName, clientName) else { return false }
                        guard debugSessionFingerprint(forToken: entry.sessionKey) == fingerprint else { return false }
                        if requireReady, entry.state != .ready {
                            return false
                        }
                        return true
                    }
                    if found != nil {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(pollMS))
                } while Date() < deadline

                let elapsed = debugDateMilliseconds(Date()) - debugDateMilliseconds(start)
                return [
                    "ok": true,
                    "op": "wait_for_reconnect",
                    "found": found != nil,
                    "elapsed_ms": elapsed,
                    "connection": found.map(debugConnectionObject) ?? NSNull()
                ]
            }

            func debugClearRoutingStatePayload(currentConnectionID: UUID, clientName: String?, allClients: Bool) -> [String: Any] {
                let resolvedClientName = clientName ?? clientIdentifier(forConnection: currentConnectionID) ?? identityContext(for: currentConnectionID)?.clientName
                let removedCount: Int
                if allClients {
                    removedCount = routingState.records.values.reduce(0) { $0 + $1.count }
                    routingState.records.removeAll()
                    lastWindowByClientSession.removeAll()
                    liveRunAffinityByClientSession.removeAll()
                } else if let resolvedClientName {
                    let keys = matchingClientKeys(for: resolvedClientName, in: Array(routingState.records.keys))
                    removedCount = keys.reduce(0) { $0 + (routingState.records[$1]?.count ?? 0) }
                    for key in keys {
                        routingState.records.removeValue(forKey: key)
                    }
                    for key in matchingClientKeys(for: resolvedClientName, in: Array(lastWindowByClientSession.keys)) {
                        lastWindowByClientSession.removeValue(forKey: key)
                    }
                    for key in matchingClientKeys(for: resolvedClientName, in: Array(liveRunAffinityByClientSession.keys)) {
                        liveRunAffinityByClientSession.removeValue(forKey: key)
                    }
                } else {
                    return [
                        "ok": false,
                        "op": "clear_routing_state",
                        "code": "invalid_params",
                        "error": "client_name must be provided or resolvable unless all_clients=true."
                    ]
                }
                saveRoutingState()
                return [
                    "ok": true,
                    "op": "clear_routing_state",
                    "cleared": true,
                    "client_name": resolvedClientName ?? NSNull(),
                    "all_clients": allClients,
                    "removed_record_count": removedCount
                ]
            }

            struct DebugExactRoutingSessionFixtureSession {
                let sessionFingerprint: String
                let expectedLastConnectionID: UUID
                let rawSessionToken: String
            }

            struct DebugExactRoutingSessionFixture {
                let restoreID: UUID
                let sessionA: DebugExactRoutingSessionFixtureSession
                let sessionB: DebugExactRoutingSessionFixtureSession
                let reboundConnectionID: UUID
            }

            struct DebugExactRoutingSessionFixtureState: Equatable {
                let persistedRecordCountByFingerprint: [String: Int]
                let lastWindowEntryCountByFingerprint: [String: Int]
                let liveRunAffinityEntryCountByFingerprint: [String: Int]
            }

            struct DebugExactRoutingSessionFixtureRestorePoint {
                let routingState: MCPRoutingState
                let lastWindowByClientSession: [String: [String: Int]]
                let liveRunAffinityByClientSession: [String: [String: LiveRunAffinity]]
                let pendingConnections: [UUID: String]
                let activeConnectionsByClient: [String: Set<UUID>]
                let clientIDByConnection: [UUID: String]
                let capabilityTokenByConnection: [UUID: String]
                let connectionIDBySessionToken: [String: UUID]
            }

            func debugClearPersistedRoutingSessionPayload(
                sessionFingerprint: String,
                expectedLastConnectionID: UUID
            ) -> [String: Any] {
                guard !debugHasActiveOrPendingRuntimeResidue(for: expectedLastConnectionID) else {
                    return debugExactRoutingSessionCleanupError(
                        sessionFingerprint: sessionFingerprint,
                        expectedLastConnectionID: expectedLastConnectionID,
                        code: "target_connection_active_or_pending",
                        message: "expected_last_connection_id remains active or pending."
                    )
                }

                var matchingRawSessionKeys = Set<String>()
                for records in routingState.records.values {
                    for record in records {
                        guard let sessionKey = record.sessionKey, !sessionKey.isEmpty else { continue }
                        if debugSessionFingerprint(forToken: sessionKey) == sessionFingerprint {
                            matchingRawSessionKeys.insert(sessionKey)
                        }
                    }
                }
                for sessionMap in lastWindowByClientSession.values {
                    for sessionKey in sessionMap.keys where !sessionKey.isEmpty {
                        if debugSessionFingerprint(forToken: sessionKey) == sessionFingerprint {
                            matchingRawSessionKeys.insert(sessionKey)
                        }
                    }
                }
                for sessionMap in liveRunAffinityByClientSession.values {
                    for sessionKey in sessionMap.keys where !sessionKey.isEmpty {
                        if debugSessionFingerprint(forToken: sessionKey) == sessionFingerprint {
                            matchingRawSessionKeys.insert(sessionKey)
                        }
                    }
                }

                guard !matchingRawSessionKeys.isEmpty else {
                    return debugExactRoutingSessionCleanupSuccess(
                        sessionFingerprint: sessionFingerprint,
                        expectedLastConnectionID: expectedLastConnectionID,
                        alreadyAbsent: true,
                        removedPersistedRecordCount: 0,
                        removedLastWindowEntryCount: 0,
                        removedLiveRunAffinityEntryCount: 0
                    )
                }
                guard matchingRawSessionKeys.count == 1, let rawSessionKey = matchingRawSessionKeys.first else {
                    return debugExactRoutingSessionCleanupError(
                        sessionFingerprint: sessionFingerprint,
                        expectedLastConnectionID: expectedLastConnectionID,
                        code: "ambiguous_session_fingerprint",
                        message: "session_fingerprint resolves to multiple persisted routing sessions."
                    )
                }

                let matchedRecords = routingState.records.flatMap { clientID, records in
                    records.compactMap { record -> (clientID: String, record: MCPRoutingState.ClientRecord)? in
                        record.sessionKey == rawSessionKey ? (clientID, record) : nil
                    }
                }
                guard !matchedRecords.isEmpty else {
                    return debugExactRoutingSessionCleanupError(
                        sessionFingerprint: sessionFingerprint,
                        expectedLastConnectionID: expectedLastConnectionID,
                        code: "unexpected_routing_state_shape",
                        message: "session_fingerprint resolved only to map residue without a persisted record."
                    )
                }
                for matchedRecord in matchedRecords {
                    guard matchedRecord.record.sessionKey == rawSessionKey,
                          !rawSessionKey.isEmpty,
                          matchedRecord.record.clientID == matchedRecord.clientID
                    else {
                        return debugExactRoutingSessionCleanupError(
                            sessionFingerprint: sessionFingerprint,
                            expectedLastConnectionID: expectedLastConnectionID,
                            code: "unexpected_routing_state_shape",
                            message: "Persisted routing record shape is inconsistent."
                        )
                    }
                    guard let lastConnectionUUID = matchedRecord.record.lastConnectionUUID else {
                        return debugExactRoutingSessionCleanupError(
                            sessionFingerprint: sessionFingerprint,
                            expectedLastConnectionID: expectedLastConnectionID,
                            code: "unexpected_routing_state_shape",
                            message: "Persisted routing record is missing last_connection_id corroboration."
                        )
                    }
                    guard lastConnectionUUID == expectedLastConnectionID else {
                        return debugExactRoutingSessionCleanupError(
                            sessionFingerprint: sessionFingerprint,
                            expectedLastConnectionID: expectedLastConnectionID,
                            code: "last_connection_id_mismatch",
                            message: "Persisted routing record does not match expected_last_connection_id."
                        )
                    }
                }

                let reverseConnectionID = connectionIDBySessionToken[rawSessionKey]
                let forwardConnectionIDs = Set(capabilityTokenByConnection.compactMap { connectionID, sessionKey in
                    sessionKey == rawSessionKey ? connectionID : nil
                })
                let activeConnectionTokenIDs = Set(connections.compactMap { connectionID, connection in
                    connection.capabilityToken == rawSessionKey ? connectionID : nil
                })
                if reverseConnectionID != nil || !forwardConnectionIDs.isEmpty || !activeConnectionTokenIDs.isEmpty {
                    guard let reverseConnectionID,
                          forwardConnectionIDs == Set([reverseConnectionID]),
                          activeConnectionTokenIDs.isEmpty || activeConnectionTokenIDs == Set([reverseConnectionID])
                    else {
                        return debugExactRoutingSessionCleanupError(
                            sessionFingerprint: sessionFingerprint,
                            expectedLastConnectionID: expectedLastConnectionID,
                            code: "unexpected_routing_state_shape",
                            message: "Session token caches are stale or inconsistent."
                        )
                    }
                    guard debugHasActiveOrPendingRuntimeResidue(for: reverseConnectionID) else {
                        return debugExactRoutingSessionCleanupError(
                            sessionFingerprint: sessionFingerprint,
                            expectedLastConnectionID: expectedLastConnectionID,
                            code: "unexpected_routing_state_shape",
                            message: "Session token caches reference a non-live connection."
                        )
                    }
                    return debugExactRoutingSessionCleanupError(
                        sessionFingerprint: sessionFingerprint,
                        expectedLastConnectionID: expectedLastConnectionID,
                        code: "session_rebound_active",
                        message: "Persisted routing session is rebound to a live connection."
                    )
                }

                var nextRecords = routingState.records
                var removedPersistedRecordCount = 0
                for clientID in Array(nextRecords.keys) {
                    guard let records = nextRecords[clientID] else { continue }
                    let retainedRecords = records.filter { $0.sessionKey != rawSessionKey }
                    removedPersistedRecordCount += records.count - retainedRecords.count
                    if retainedRecords.isEmpty {
                        nextRecords.removeValue(forKey: clientID)
                    } else {
                        nextRecords[clientID] = retainedRecords
                    }
                }

                var nextLastWindowByClientSession = lastWindowByClientSession
                var removedLastWindowEntryCount = 0
                for clientID in Array(nextLastWindowByClientSession.keys) {
                    guard var sessionMap = nextLastWindowByClientSession[clientID] else { continue }
                    if sessionMap.removeValue(forKey: rawSessionKey) != nil {
                        removedLastWindowEntryCount += 1
                    }
                    if sessionMap.isEmpty {
                        nextLastWindowByClientSession.removeValue(forKey: clientID)
                    } else {
                        nextLastWindowByClientSession[clientID] = sessionMap
                    }
                }

                var nextLiveRunAffinityByClientSession = liveRunAffinityByClientSession
                var removedLiveRunAffinityEntryCount = 0
                for clientID in Array(nextLiveRunAffinityByClientSession.keys) {
                    guard var sessionMap = nextLiveRunAffinityByClientSession[clientID] else { continue }
                    if sessionMap.removeValue(forKey: rawSessionKey) != nil {
                        removedLiveRunAffinityEntryCount += 1
                    }
                    if sessionMap.isEmpty {
                        nextLiveRunAffinityByClientSession.removeValue(forKey: clientID)
                    } else {
                        nextLiveRunAffinityByClientSession[clientID] = sessionMap
                    }
                }

                routingState.records = nextRecords
                lastWindowByClientSession = nextLastWindowByClientSession
                liveRunAffinityByClientSession = nextLiveRunAffinityByClientSession
                if removedPersistedRecordCount > 0 {
                    saveRoutingState()
                }
                return debugExactRoutingSessionCleanupSuccess(
                    sessionFingerprint: sessionFingerprint,
                    expectedLastConnectionID: expectedLastConnectionID,
                    alreadyAbsent: false,
                    removedPersistedRecordCount: removedPersistedRecordCount,
                    removedLastWindowEntryCount: removedLastWindowEntryCount,
                    removedLiveRunAffinityEntryCount: removedLiveRunAffinityEntryCount
                )
            }

            private func debugHasActiveOrPendingRuntimeResidue(for connectionID: UUID) -> Bool {
                connections[connectionID] != nil
                    || connectionTasks[connectionID] != nil
                    || pendingConnections[connectionID] != nil
                    || bootstrapReservations[connectionID] != nil
                    || clientIDByConnection[connectionID] != nil
                    || activeConnectionsByClient.values.contains { $0.contains(connectionID) }
                    || callLimiters[connectionID] != nil
            }

            private func debugExactRoutingSessionCleanupSuccess(
                sessionFingerprint: String,
                expectedLastConnectionID: UUID,
                alreadyAbsent: Bool,
                removedPersistedRecordCount: Int,
                removedLastWindowEntryCount: Int,
                removedLiveRunAffinityEntryCount: Int
            ) -> [String: Any] {
                let removedTotalCount = removedPersistedRecordCount
                    + removedLastWindowEntryCount
                    + removedLiveRunAffinityEntryCount
                return [
                    "ok": true,
                    "op": "clear_persisted_routing_session",
                    "session_fingerprint": sessionFingerprint,
                    "expected_last_connection_id": expectedLastConnectionID.uuidString,
                    "already_absent": alreadyAbsent,
                    "changed": removedTotalCount > 0,
                    "removed_persisted_record_count": removedPersistedRecordCount,
                    "removed_last_window_entry_count": removedLastWindowEntryCount,
                    "removed_live_run_affinity_entry_count": removedLiveRunAffinityEntryCount,
                    "removed_total_count": removedTotalCount
                ]
            }

            private func debugExactRoutingSessionCleanupError(
                sessionFingerprint: String,
                expectedLastConnectionID: UUID,
                code: String,
                message: String
            ) -> [String: Any] {
                [
                    "ok": false,
                    "op": "clear_persisted_routing_session",
                    "session_fingerprint": sessionFingerprint,
                    "expected_last_connection_id": expectedLastConnectionID.uuidString,
                    "code": code,
                    "error": message
                ]
            }

            func debugSeedExactRoutingSessionFixture() -> DebugExactRoutingSessionFixture {
                let clientID = AgentProviderKind.codexMCPClientID
                let sessionAToken = "debug-exact-routing-session-a"
                let sessionBToken = "debug-exact-routing-session-b"
                let sessionAConnectionID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
                let sessionBConnectionID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
                let reboundConnectionID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
                let restoreID = UUID()
                debugExactRoutingSessionRestorePoints[restoreID] = DebugExactRoutingSessionFixtureRestorePoint(
                    routingState: routingState,
                    lastWindowByClientSession: lastWindowByClientSession,
                    liveRunAffinityByClientSession: liveRunAffinityByClientSession,
                    pendingConnections: pendingConnections,
                    activeConnectionsByClient: activeConnectionsByClient,
                    clientIDByConnection: clientIDByConnection,
                    capabilityTokenByConnection: capabilityTokenByConnection,
                    connectionIDBySessionToken: connectionIDBySessionToken
                )

                debugRemoveExactRoutingSessionFixtureToken(sessionAToken)
                debugRemoveExactRoutingSessionFixtureToken(sessionBToken)
                debugRemoveExactRoutingSessionFixtureRuntimeResidue(for: sessionAConnectionID)
                debugRemoveExactRoutingSessionFixtureRuntimeResidue(for: sessionBConnectionID)
                debugRemoveExactRoutingSessionFixtureRuntimeResidue(for: reboundConnectionID)

                routingState.records[clientID, default: []].append(contentsOf: [
                    MCPRoutingState.ClientRecord(
                        clientID: clientID,
                        lastTransport: .network,
                        sessionKey: sessionAToken,
                        lastWindowID: 9101,
                        lastWorkspaceID: nil,
                        lastWorkspaceInstanceNumber: nil,
                        lastConnectionUUID: sessionAConnectionID,
                        lastSeenAt: Date(timeIntervalSince1970: 1_700_000_001)
                    ),
                    MCPRoutingState.ClientRecord(
                        clientID: clientID,
                        lastTransport: .network,
                        sessionKey: sessionBToken,
                        lastWindowID: 9102,
                        lastWorkspaceID: nil,
                        lastWorkspaceInstanceNumber: nil,
                        lastConnectionUUID: sessionBConnectionID,
                        lastSeenAt: Date(timeIntervalSince1970: 1_700_000_002)
                    )
                ])
                lastWindowByClientSession[clientID, default: [:]][sessionAToken] = 9101
                lastWindowByClientSession[clientID, default: [:]][sessionBToken] = 9102
                liveRunAffinityByClientSession[clientID, default: [:]][sessionAToken] = LiveRunAffinity(
                    windowID: 9101,
                    runID: UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!,
                    purpose: .agentModeRun,
                    lastSeenAt: Date(timeIntervalSince1970: 1_700_000_001)
                )
                liveRunAffinityByClientSession[clientID, default: [:]][sessionBToken] = LiveRunAffinity(
                    windowID: 9102,
                    runID: UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!,
                    purpose: .agentModeRun,
                    lastSeenAt: Date(timeIntervalSince1970: 1_700_000_002)
                )
                saveRoutingState()

                return DebugExactRoutingSessionFixture(
                    restoreID: restoreID,
                    sessionA: DebugExactRoutingSessionFixtureSession(
                        sessionFingerprint: debugSessionFingerprint(forToken: sessionAToken)!,
                        expectedLastConnectionID: sessionAConnectionID,
                        rawSessionToken: sessionAToken
                    ),
                    sessionB: DebugExactRoutingSessionFixtureSession(
                        sessionFingerprint: debugSessionFingerprint(forToken: sessionBToken)!,
                        expectedLastConnectionID: sessionBConnectionID,
                        rawSessionToken: sessionBToken
                    ),
                    reboundConnectionID: reboundConnectionID
                )
            }

            func debugSetExactRoutingSessionFixtureTargetActive(
                _ session: DebugExactRoutingSessionFixtureSession,
                active: Bool
            ) {
                let clientID = AgentProviderKind.codexMCPClientID
                if active {
                    clientIDByConnection[session.expectedLastConnectionID] = clientID
                    activeConnectionsByClient[clientID, default: []].insert(session.expectedLastConnectionID)
                } else {
                    debugRemoveExactRoutingSessionFixtureRuntimeResidue(for: session.expectedLastConnectionID)
                }
            }

            func debugSetExactRoutingSessionFixtureTargetPending(
                _ session: DebugExactRoutingSessionFixtureSession,
                pending: Bool
            ) {
                if pending {
                    pendingConnections[session.expectedLastConnectionID] = AgentProviderKind.codexMCPClientID
                } else {
                    pendingConnections.removeValue(forKey: session.expectedLastConnectionID)
                }
            }

            func debugSetExactRoutingSessionFixtureReboundActive(
                _ fixture: DebugExactRoutingSessionFixture,
                active: Bool
            ) {
                let clientID = AgentProviderKind.codexMCPClientID
                let reboundConnectionID = fixture.reboundConnectionID
                if active {
                    debugRemoveExactRoutingSessionFixtureRuntimeResidue(for: reboundConnectionID)
                    debugRemoveExactRoutingSessionFixtureTokenBindings(fixture.sessionA.rawSessionToken)
                    clientIDByConnection[reboundConnectionID] = clientID
                    activeConnectionsByClient[clientID, default: []].insert(reboundConnectionID)
                    capabilityTokenByConnection[reboundConnectionID] = fixture.sessionA.rawSessionToken
                    connectionIDBySessionToken[fixture.sessionA.rawSessionToken] = reboundConnectionID
                } else {
                    debugRemoveExactRoutingSessionFixtureRuntimeResidue(for: reboundConnectionID)
                    debugRemoveExactRoutingSessionFixtureTokenBindings(fixture.sessionA.rawSessionToken)
                }
            }

            func debugExactRoutingSessionFixtureState() -> DebugExactRoutingSessionFixtureState {
                var persistedRecordCountByFingerprint: [String: Int] = [:]
                var lastWindowEntryCountByFingerprint: [String: Int] = [:]
                var liveRunAffinityEntryCountByFingerprint: [String: Int] = [:]
                func increment(_ sessionToken: String?, counts: inout [String: Int]) {
                    guard let sessionToken,
                          !sessionToken.isEmpty,
                          let fingerprint = debugSessionFingerprint(forToken: sessionToken)
                    else { return }
                    counts[fingerprint, default: 0] += 1
                }
                for records in routingState.records.values {
                    for record in records {
                        increment(record.sessionKey, counts: &persistedRecordCountByFingerprint)
                    }
                }
                for sessionMap in lastWindowByClientSession.values {
                    for sessionToken in sessionMap.keys {
                        increment(sessionToken, counts: &lastWindowEntryCountByFingerprint)
                    }
                }
                for sessionMap in liveRunAffinityByClientSession.values {
                    for sessionToken in sessionMap.keys {
                        increment(sessionToken, counts: &liveRunAffinityEntryCountByFingerprint)
                    }
                }
                return DebugExactRoutingSessionFixtureState(
                    persistedRecordCountByFingerprint: persistedRecordCountByFingerprint,
                    lastWindowEntryCountByFingerprint: lastWindowEntryCountByFingerprint,
                    liveRunAffinityEntryCountByFingerprint: liveRunAffinityEntryCountByFingerprint
                )
            }

            func debugRestoreExactRoutingSessionFixture(_ fixture: DebugExactRoutingSessionFixture) -> Bool {
                guard let restorePoint = debugExactRoutingSessionRestorePoints.removeValue(forKey: fixture.restoreID) else {
                    return false
                }
                routingState = restorePoint.routingState
                lastWindowByClientSession = restorePoint.lastWindowByClientSession
                liveRunAffinityByClientSession = restorePoint.liveRunAffinityByClientSession
                pendingConnections = restorePoint.pendingConnections
                activeConnectionsByClient = restorePoint.activeConnectionsByClient
                clientIDByConnection = restorePoint.clientIDByConnection
                capabilityTokenByConnection = restorePoint.capabilityTokenByConnection
                connectionIDBySessionToken = restorePoint.connectionIDBySessionToken
                saveRoutingState()
                return debugEncodedRoutingState(routingState) == debugEncodedRoutingState(restorePoint.routingState)
                    && lastWindowByClientSession == restorePoint.lastWindowByClientSession
                    && debugLiveRunAffinitiesEqual(liveRunAffinityByClientSession, restorePoint.liveRunAffinityByClientSession)
                    && pendingConnections == restorePoint.pendingConnections
                    && activeConnectionsByClient == restorePoint.activeConnectionsByClient
                    && clientIDByConnection == restorePoint.clientIDByConnection
                    && capabilityTokenByConnection == restorePoint.capabilityTokenByConnection
                    && connectionIDBySessionToken == restorePoint.connectionIDBySessionToken
            }

            private func debugRemoveExactRoutingSessionFixtureToken(_ sessionToken: String) {
                for clientID in Array(routingState.records.keys) {
                    guard let records = routingState.records[clientID] else { continue }
                    let retainedRecords = records.filter { $0.sessionKey != sessionToken }
                    if retainedRecords.isEmpty {
                        routingState.records.removeValue(forKey: clientID)
                    } else {
                        routingState.records[clientID] = retainedRecords
                    }
                }
                for clientID in Array(lastWindowByClientSession.keys) {
                    lastWindowByClientSession[clientID]?.removeValue(forKey: sessionToken)
                    if lastWindowByClientSession[clientID]?.isEmpty == true {
                        lastWindowByClientSession.removeValue(forKey: clientID)
                    }
                }
                for clientID in Array(liveRunAffinityByClientSession.keys) {
                    liveRunAffinityByClientSession[clientID]?.removeValue(forKey: sessionToken)
                    if liveRunAffinityByClientSession[clientID]?.isEmpty == true {
                        liveRunAffinityByClientSession.removeValue(forKey: clientID)
                    }
                }
                debugRemoveExactRoutingSessionFixtureTokenBindings(sessionToken)
            }

            private func debugRemoveExactRoutingSessionFixtureTokenBindings(_ sessionToken: String) {
                connectionIDBySessionToken.removeValue(forKey: sessionToken)
                for connectionID in capabilityTokenByConnection.compactMap({ connectionID, token in
                    token == sessionToken ? connectionID : nil
                }) {
                    capabilityTokenByConnection.removeValue(forKey: connectionID)
                }
            }

            private func debugRemoveExactRoutingSessionFixtureRuntimeResidue(for connectionID: UUID) {
                pendingConnections.removeValue(forKey: connectionID)
                clientIDByConnection.removeValue(forKey: connectionID)
                capabilityTokenByConnection.removeValue(forKey: connectionID)
                for sessionToken in connectionIDBySessionToken.compactMap({ sessionToken, mappedConnectionID in
                    mappedConnectionID == connectionID ? sessionToken : nil
                }) {
                    connectionIDBySessionToken.removeValue(forKey: sessionToken)
                }
                for clientID in Array(activeConnectionsByClient.keys) {
                    activeConnectionsByClient[clientID]?.remove(connectionID)
                    if activeConnectionsByClient[clientID]?.isEmpty == true {
                        activeConnectionsByClient.removeValue(forKey: clientID)
                    }
                }
            }

            private func debugEncodedRoutingState(_ state: MCPRoutingState) -> Data? {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                return try? encoder.encode(state)
            }

            private func debugLiveRunAffinitiesEqual(
                _ lhs: [String: [String: LiveRunAffinity]],
                _ rhs: [String: [String: LiveRunAffinity]]
            ) -> Bool {
                guard Set(lhs.keys) == Set(rhs.keys) else { return false }
                for clientID in lhs.keys {
                    guard let leftSessions = lhs[clientID], let rightSessions = rhs[clientID] else { return false }
                    guard Set(leftSessions.keys) == Set(rightSessions.keys) else { return false }
                    for sessionToken in leftSessions.keys {
                        guard let left = leftSessions[sessionToken], let right = rightSessions[sessionToken] else { return false }
                        guard left.windowID == right.windowID,
                              left.runID == right.runID,
                              left.purpose == right.purpose,
                              left.lastSeenAt == right.lastSeenAt
                        else { return false }
                    }
                }
                return true
            }

            func debugSeedRoutingAffinityPayload(connectionID: UUID, windowID: Int) async -> [String: Any] {
                let exists = await MainActor.run { WindowStatesManager.shared.hasWindow(id: windowID) }
                guard exists else {
                    return ["ok": false, "op": "seed_routing_affinity", "code": "invalid_params", "error": "No window found for window_id \(windowID)."]
                }
                guard connections[connectionID] != nil else {
                    return ["ok": false, "op": "seed_routing_affinity", "code": "invalid_params", "error": "connection_id is not an active connection."]
                }
                setConnectionWindowMapping(connectionID, windowID: windowID)
                let clientID = clientIdentifier(forConnection: connectionID)
                let sessionPresent = sessionToken(for: connectionID) != nil
                let didPersist = clientID != nil && sessionPresent
                if let clientID {
                    await updateRoutingRecordForConnection(connectionID, clientID: clientID)
                }
                return [
                    "ok": true,
                    "op": "seed_routing_affinity",
                    "connection_id": connectionID.uuidString,
                    "window_id": windowID,
                    "session_fingerprint": debugSessionFingerprint(forConnection: connectionID) ?? NSNull(),
                    "client_name": clientID ?? NSNull(),
                    "persisted": didPersist,
                    "persist_reason": didPersist ? "updated" : (sessionPresent ? "missing_client_id" : "missing_session_key")
                ]
            }

            private func debugSetRestartStatus(_ restartID: UUID, state: String, error: String? = nil) {
                debugRestartStatesByID[restartID] = DebugRestartStatus(
                    restartID: restartID,
                    state: state,
                    lastError: error,
                    updatedAt: Date()
                )
                if debugRestartStatesByID.count > debugRestartStatusLimit {
                    let oldest = debugRestartStatesByID.values.sorted { $0.updatedAt < $1.updatedAt }.prefix(debugRestartStatesByID.count - debugRestartStatusLimit).map(\.restartID)
                    for id in oldest {
                        debugRestartStatesByID.removeValue(forKey: id)
                    }
                }
            }

            func debugScheduleShutdownAndRestartPayload(restartID: UUID, delayMS: Int, downMS: Int, mode: String) -> [String: Any] {
                debugSetRestartStatus(restartID, state: "scheduled")
                debugRecordConnectionEvent("restart_scheduled", restartID: restartID, reason: mode)
                Task { [weak self] in
                    guard let self else { return }
                    try? await Task.sleep(for: .milliseconds(delayMS))
                    await debugSetRestartStatus(restartID, state: "stopping")
                    await debugRecordConnectionEvent("restart_stop_begin", restartID: restartID, reason: mode)
                    await stop()
                    await debugSetRestartStatus(restartID, state: "down")
                    await debugRecordConnectionEvent("restart_stop_end", restartID: restartID, reason: mode)
                    if downMS > 0 {
                        try? await Task.sleep(for: .milliseconds(downMS))
                    }
                    await debugSetRestartStatus(restartID, state: "starting")
                    await debugRecordConnectionEvent("restart_start_begin", restartID: restartID, reason: mode)
                    await start()
                    try? await Task.sleep(for: .milliseconds(100))
                    await ensureBootstrapHealthy(force: true)
                    await debugSetRestartStatus(restartID, state: "completed")
                    await debugRecordConnectionEvent("restart_start_end", restartID: restartID, reason: mode)
                }
                return [
                    "ok": true,
                    "op": "shutdown_and_restart",
                    "scheduled": true,
                    "restart_id": restartID.uuidString,
                    "mode": mode,
                    "delay_ms": delayMS,
                    "down_ms": downMS,
                    "socket_path": resolvedBootstrapSocketURL().path,
                    "scheduled_at_ms": debugDateMilliseconds(Date())
                ]
            }

            func debugRestartStatusPayload(restartID: UUID?) -> [String: Any] {
                let status: DebugRestartStatus? = if let restartID {
                    debugRestartStatesByID[restartID]
                } else {
                    debugRestartStatesByID.values.sorted { $0.updatedAt > $1.updatedAt }.first
                }
                return [
                    "ok": true,
                    "op": "restart_status",
                    "restart_id": status?.restartID.uuidString ?? restartID?.uuidString ?? NSNull(),
                    "state": status?.state ?? "none",
                    "last_error": status?.lastError ?? NSNull(),
                    "updated_at_ms": status.map { debugDateMilliseconds($0.updatedAt) } ?? NSNull()
                ]
            }
        #endif
    }
#endif
