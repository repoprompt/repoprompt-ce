import Combine
import CryptoKit
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension WorkspaceManagerViewModel {
    // MARK: - Switch

    nonisolated static let emptyWorkspaceDisplayName = "Workspace Chooser"

    func beginWorkspaceSwitchOperation(
        to newWorkspace: WorkspaceModel?,
        reason: String,
        deletionToken: WorkspaceDeletionCancellationToken? = nil
    ) -> UUID? {
        guard activeWorkspaceSwitch == nil,
              deletionToken?.isActive ?? true
        else { return nil }
        let operationID = UUID()
        let now = switchTimingPolicy.now()
        setActiveWorkspaceSwitch(
            WorkspaceSwitchActivity(
                operationID: operationID,
                previousWorkspaceID: activeWorkspaceID,
                previousWorkspaceName: activeWorkspace?.name,
                targetWorkspaceID: newWorkspace?.id,
                targetWorkspaceName: newWorkspace?.name ?? Self.emptyWorkspaceDisplayName,
                reason: reason,
                phase: .preparing,
                startedAt: now,
                phaseStartedAt: now
            )
        )
        setIsSwitchingWorkspace(true)
        if let deletionToken {
            deletionCancellationTokenByWorkspaceSwitchOperationID[operationID] = deletionToken
        }
        #if DEBUG
            if let newWorkspace {
                debugRecordCodemapFullLoadAccepted(
                    operationID: operationID,
                    targetWorkspaceID: newWorkspace.id
                )
            }
        #endif
        return operationID
    }

    func ownsWorkspaceSwitchOperation(_ operationID: UUID) -> Bool {
        activeWorkspaceSwitch?.operationID == operationID
    }

    private func deletionTokenAllowsSwitchMutation(_ operationID: UUID) -> Bool {
        guard let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID] else {
            return true
        }
        return deletionToken.isActive || recoveringWorkspaceSwitchOperationID == operationID
    }

    func advanceWorkspaceSwitchOperation(
        _ operationID: UUID,
        to phase: WorkspaceSwitchPhase
    ) {
        guard let activity = activeWorkspaceSwitch,
              activity.operationID == operationID,
              activity.phase != phase
        else { return }
        setActiveWorkspaceSwitch(
            WorkspaceSwitchActivity(
                operationID: activity.operationID,
                previousWorkspaceID: activity.previousWorkspaceID,
                previousWorkspaceName: activity.previousWorkspaceName,
                targetWorkspaceID: activity.targetWorkspaceID,
                targetWorkspaceName: activity.targetWorkspaceName,
                reason: activity.reason,
                phase: phase,
                startedAt: activity.startedAt,
                phaseStartedAt: switchTimingPolicy.now()
            )
        )
        #if DEBUG
            workspaceSwitchPhaseDidChangeHandlerForTesting?(phase)
        #endif
    }

    private func finishWorkspaceSwitchOperation(_ operationID: UUID) {
        if let pending = pendingSwitchConfirmationRequest,
           pending.operationID == operationID
        {
            pendingSwitchConfirmationRequest = nil
            setPendingSwitchConfirmation(nil)
            pending.continuation.resume(returning: false)
        }
        guard ownsWorkspaceSwitchOperation(operationID) else {
            deletionCancellationTokenByWorkspaceSwitchOperationID.removeValue(forKey: operationID)
            return
        }
        let finishedTargetWorkspaceID = activeWorkspaceSwitch?.targetWorkspaceID
        if returnToEmptyAfterSwitchCancellationOperationID == operationID {
            returnToEmptyAfterSwitchCancellationOperationID = nil
        }
        if committedWorkspaceSwitchOperationID == operationID {
            committedWorkspaceSwitchOperationID = nil
        }
        if recoveringWorkspaceSwitchOperationID == operationID {
            recoveringWorkspaceSwitchOperationID = nil
        }
        if rootsUnloadedWorkspaceSwitchOperationID == operationID {
            rootsUnloadedWorkspaceSwitchOperationID = nil
        }
        setActiveWorkspaceSwitch(nil)
        setIsSwitchingWorkspace(false)
        deletionCancellationTokenByWorkspaceSwitchOperationID.removeValue(forKey: operationID)
        drainPendingRepoPathSyncIfNeeded()
        notifySwitchingComplete()
        #if DEBUG
            workspaceSwitchDidFinishHandlerForTesting?(finishedTargetWorkspaceID)
        #endif
    }

    func markWorkspaceSwitchCommitted(_ operationID: UUID) {
        guard ownsWorkspaceSwitchOperation(operationID),
              deletionTokenAllowsSwitchMutation(operationID)
        else { return }
        committedWorkspaceSwitchOperationID = operationID
    }

    func markWorkspaceSwitchRootsUnloaded(_ operationID: UUID) {
        guard ownsWorkspaceSwitchOperation(operationID) else { return }
        rootsUnloadedWorkspaceSwitchOperationID = operationID
    }

    private func clearWorkspaceSwitchBlockedNotice(blockedBy operationID: UUID) {
        guard pendingWorkspaceSwitchBlockedNotice?.isBlocked(by: operationID) == true else { return }
        setPendingWorkspaceSwitchBlockedNotice(nil)
    }

    private func retargetWorkspaceSwitchOperation(
        _ operationID: UUID,
        to workspace: WorkspaceModel?,
        reason: String
    ) {
        guard let activity = activeWorkspaceSwitch,
              activity.operationID == operationID,
              deletionTokenAllowsSwitchMutation(operationID)
        else { return }
        setActiveWorkspaceSwitch(
            WorkspaceSwitchActivity(
                operationID: activity.operationID,
                previousWorkspaceID: activity.previousWorkspaceID,
                previousWorkspaceName: activity.previousWorkspaceName,
                targetWorkspaceID: workspace?.id,
                targetWorkspaceName: workspace?.name ?? Self.emptyWorkspaceDisplayName,
                reason: reason,
                phase: .preparing,
                startedAt: activity.startedAt,
                phaseStartedAt: switchTimingPolicy.now()
            )
        )
        #if DEBUG
            workspaceSwitchPhaseDidChangeHandlerForTesting?(.preparing)
        #endif
    }

    func completeWorkspaceSwitchOperation(
        _ operationID: UUID,
        originalResult: WorkspaceSwitchResult
    ) async -> WorkspaceSwitchResult {
        let originalActivity = activeWorkspaceSwitch
        let crossedDestructiveBoundary = rootsUnloadedWorkspaceSwitchOperationID == operationID
            || activeWorkspaceID != originalActivity?.previousWorkspaceID
        let deletionTokenExpired = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID]?.isActive == false
        if deletionTokenExpired, !originalResult.didSwitch, !crossedDestructiveBoundary {
            let finalResult: WorkspaceSwitchResult
            let targetName = activeWorkspaceSwitch?.targetWorkspaceName ?? "workspace"
            finalResult = .cancelled(
                "Workspace switch to \"\(targetName)\" was cancelled because deletion teardown timed out."
            )
            invalidateWorkspaceSearchReadiness()
            #if DEBUG
                debugRecordCodemapFullLoadCompletion(operationID: operationID, result: finalResult)
            #endif
            finishWorkspaceSwitchOperation(operationID)
            return finalResult
        }
        var finalResult = originalResult
        let explicitlyRequestedRecovery = returnToEmptyAfterSwitchCancellationOperationID == operationID
        let needsRecovery = !originalResult.didSwitch
            && committedWorkspaceSwitchOperationID != operationID
            && (explicitlyRequestedRecovery || crossedDestructiveBoundary)

        if !originalResult.didSwitch,
           !needsRecovery,
           committedWorkspaceSwitchOperationID != operationID
        {
            invalidateWorkspaceSearchReadiness()
        }

        if needsRecovery, let originalActivity {
            returnToEmptyAfterSwitchCancellationOperationID = nil
            let recoveryResult = await recoverWorkspaceSwitch(
                operationID: operationID,
                originalActivity: originalActivity,
                explicitlyReturnToEmpty: explicitlyRequestedRecovery,
                allowExpiredDeletionRecovery: deletionTokenExpired && crossedDestructiveBoundary
            )
            if !recoveryResult.didSwitch {
                let detail = recoveryResult.message ?? "Unknown recovery failure."
                let message = "Workspace switch recovery could not restore a usable workspace: \(detail)"
                setPendingWorkspaceSwitchBlockedNotice(WorkspaceSwitchBlockedNotice(message: message))
                finalResult = .blocked(message)
            }
        }
        if finalResult.didSwitch, committedWorkspaceSwitchOperationID == operationID {
            clearWorkspaceSwitchBlockedNotice(blockedBy: operationID)
        }
        #if DEBUG
            debugRecordCodemapFullLoadCompletion(operationID: operationID, result: finalResult)
        #endif
        finishWorkspaceSwitchOperation(operationID)
        return finalResult
    }

    private func recoverWorkspaceSwitch(
        operationID: UUID,
        originalActivity: WorkspaceSwitchActivity,
        explicitlyReturnToEmpty: Bool,
        allowExpiredDeletionRecovery: Bool = false
    ) async -> WorkspaceSwitchResult {
        guard ownsWorkspaceSwitchOperation(operationID) else {
            return .blocked("Workspace switch recovery lost operation ownership.")
        }
        if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
           !deletionToken.isActive,
           !allowExpiredDeletionRecovery
        {
            return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
        }

        var previousRecoveryTarget: WorkspaceModel?
        if !explicitlyReturnToEmpty,
           let previousWorkspaceID = originalActivity.previousWorkspaceID,
           previousWorkspaceID != originalActivity.targetWorkspaceID,
           let previousWorkspace = workspaces.first(where: { $0.id == previousWorkspaceID }),
           !previousWorkspace.isSystemWorkspace
        {
            previousRecoveryTarget = previousWorkspace
        }

        recoveringWorkspaceSwitchOperationID = operationID
        defer {
            if recoveringWorkspaceSwitchOperationID == operationID {
                recoveringWorkspaceSwitchOperationID = nil
            }
        }
        committedWorkspaceSwitchOperationID = nil
        #if DEBUG
            if let workspaceSwitchRecoveryWillBeginHandlerForTesting {
                await workspaceSwitchRecoveryWillBeginHandlerForTesting()
            }
        #endif
        if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
           !deletionToken.isActive,
           !allowExpiredDeletionRecovery
        {
            return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
        }

        var failures: [String] = []
        let recoveryReason = explicitlyReturnToEmpty
            ? "returnToEmptyAfterCancellation"
            : "recoverAfterPrecommitFailure"
        let deletionToken = allowExpiredDeletionRecovery
            ? nil
            : deletionCancellationTokenByWorkspaceSwitchOperationID[operationID]

        if let recoveryTarget = previousRecoveryTarget {
            guard ownsWorkspaceSwitchOperation(operationID) else {
                return .blocked("Workspace switch recovery was superseded before fallback activation.")
            }
            if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
               !deletionToken.isActive,
               !allowExpiredDeletionRecovery
            {
                return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
            }
            if activeWorkspaceID == recoveryTarget.id,
               rootsUnloadedWorkspaceSwitchOperationID != operationID
            {
                return .switched
            }
            if let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: recoveryTarget.id) {
                defer { workspaceActivityCoordinator.endActivation(activationLease) }
                committedWorkspaceSwitchOperationID = nil
                retargetWorkspaceSwitchOperation(
                    operationID,
                    to: recoveryTarget,
                    reason: recoveryReason
                )
                let recoveryTask = Task { @MainActor [weak self] in
                    guard let self else {
                        return WorkspaceSwitchResult.blocked("Workspace switch recovery manager was released.")
                    }
                    return await performWorkspaceSwitch(
                        to: recoveryTarget,
                        saveState: false,
                        reason: recoveryReason,
                        operationID: operationID,
                        deletionToken: deletionToken
                    )
                }
                let result = await recoveryTask.value
                if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
                   !deletionToken.isActive,
                   !allowExpiredDeletionRecovery
                {
                    return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
                }
                if result.didSwitch {
                    return result
                }
                failures.append("\(recoveryTarget.name): \(result.message ?? "unknown failure")")
            } else {
                failures.append("Workspace \"\(recoveryTarget.name)\" cannot be activated during recovery.")
            }
        }

        guard ownsWorkspaceSwitchOperation(operationID) else {
            return .blocked("Workspace switch recovery was superseded before fallback activation.")
        }
        if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
           !deletionToken.isActive,
           !allowExpiredDeletionRecovery
        {
            return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
        }
        if activeWorkspaceID == nil,
           rootsUnloadedWorkspaceSwitchOperationID != operationID
        {
            return .switched
        }
        committedWorkspaceSwitchOperationID = nil
        retargetWorkspaceSwitchOperation(
            operationID,
            to: nil,
            reason: recoveryReason
        )
        let emptyRecoveryTask = Task { @MainActor [weak self] in
            guard let self else {
                return WorkspaceSwitchResult.blocked("Workspace switch recovery manager was released.")
            }
            return await performExitToEmptyWorkspace(
                saveState: false,
                reason: recoveryReason,
                operationID: operationID,
                deletionToken: deletionToken
            )
        }
        let emptyResult = await emptyRecoveryTask.value
        if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
           !deletionToken.isActive,
           !allowExpiredDeletionRecovery
        {
            return .cancelled("Workspace switch recovery was cancelled because deletion teardown timed out.")
        }
        if emptyResult.didSwitch {
            return emptyResult
        }
        failures.append("\(Self.emptyWorkspaceDisplayName): \(emptyResult.message ?? "unknown failure")")
        return .blocked(failures.joined(separator: "; "))
    }

    private func blockageReport(
        requestedTargetID: UUID?,
        requestedTargetName: String,
        activeSwitch: WorkspaceSwitchActivity,
        messageOverride: String? = nil
    ) -> WorkspaceSwitchBlockageReport {
        let now = switchTimingPolicy.now()
        let totalAge = max(0, now.timeIntervalSince(activeSwitch.startedAt))
        let phaseAge = max(0, now.timeIntervalSince(activeSwitch.phaseStartedAt))
        let isStale = totalAge >= switchTimingPolicy.staleThreshold
        let stateLabel = isStale ? "stale" : "active"
        let formattedTotalAge = String(format: "%.1f", totalAge)
        let formattedPhaseAge = String(format: "%.1f", phaseAge)
        let message = messageOverride ??
            "Workspace switch to \"\(requestedTargetName)\" is blocked by a \(stateLabel) switch to \"\(activeSwitch.targetWorkspaceName)\" (reason: \(activeSwitch.reason), phase: \(activeSwitch.phase.displayName), total age: \(formattedTotalAge)s, phase age: \(formattedPhaseAge)s)."
        return WorkspaceSwitchBlockageReport(
            requestedTargetWorkspaceID: requestedTargetID,
            requestedTargetWorkspaceName: requestedTargetName,
            activeSwitch: activeSwitch,
            totalAge: totalAge,
            phaseAge: phaseAge,
            isStale: isStale,
            message: message
        )
    }

    private func blockageReport(
        requestedWorkspace: WorkspaceModel,
        activeSwitch: WorkspaceSwitchActivity,
        messageOverride: String? = nil
    ) -> WorkspaceSwitchBlockageReport {
        blockageReport(
            requestedTargetID: requestedWorkspace.id,
            requestedTargetName: requestedWorkspace.name,
            activeSwitch: activeSwitch,
            messageOverride: messageOverride
        )
    }

    private func publishWorkspaceSwitchBlockage(_ report: WorkspaceSwitchBlockageReport) {
        setLastWorkspaceSwitchBlockageReport(report)
        if report.isStale {
            Self.logger.error("\(report.message, privacy: .public)")
        } else {
            Self.logger.info("\(report.message, privacy: .public)")
        }
    }

    func concurrentWorkspaceSwitchResult(
        requestedWorkspace: WorkspaceModel
    ) -> WorkspaceSwitchResult? {
        concurrentWorkspaceSwitchResult(
            requestedTargetID: requestedWorkspace.id,
            requestedTargetName: requestedWorkspace.name
        )
    }

    func concurrentWorkspaceSwitchResult(
        requestedTargetID: UUID?,
        requestedTargetName: String
    ) -> WorkspaceSwitchResult? {
        guard let activeSwitch = activeWorkspaceSwitch else { return nil }
        let report = blockageReport(
            requestedTargetID: requestedTargetID,
            requestedTargetName: requestedTargetName,
            activeSwitch: activeSwitch
        )
        publishWorkspaceSwitchBlockage(report)
        return .blocked(report.message)
    }

    /// Fallback recovery never publishes the requested destination, even if the fallback commits.
    var hasCommittedRequestedWorkspaceSwitch: Bool {
        committedWorkspaceSwitchOperationID != nil && recoveringWorkspaceSwitchOperationID == nil
    }

    func cancellationResult(
        operationID: UUID,
        targetWorkspace: WorkspaceModel,
        boundary: String
    ) -> WorkspaceSwitchResult? {
        cancellationResult(
            operationID: operationID,
            targetWorkspaceName: targetWorkspace.name,
            boundary: boundary
        )
    }

    func cancellationResult(
        operationID: UUID,
        targetWorkspaceName: String,
        boundary: String
    ) -> WorkspaceSwitchResult? {
        guard ownsWorkspaceSwitchOperation(operationID) else {
            return .cancelled("Workspace switch to \"\(targetWorkspaceName)\" was superseded at \(boundary).")
        }
        if committedWorkspaceSwitchOperationID == operationID
            || recoveringWorkspaceSwitchOperationID == operationID
        {
            return nil
        }
        if let deletionToken = deletionCancellationTokenByWorkspaceSwitchOperationID[operationID],
           !deletionToken.isActive
        {
            return .cancelled(
                "Workspace switch to \"\(targetWorkspaceName)\" was cancelled because deletion teardown timed out at \(boundary)."
            )
        }
        guard Task.isCancelled || returnToEmptyAfterSwitchCancellationOperationID == operationID else { return nil }
        return .cancelled("Workspace switch to \"\(targetWorkspaceName)\" was cancelled at \(boundary).")
    }

    private func waitForChatBusyToClear() async -> Bool {
        guard isChatBusy else { return true }
        var remaining = switchTimingPolicy.chatBusySettleTimeoutNanoseconds
        let pollInterval = max(1, switchTimingPolicy.chatBusyPollIntervalNanoseconds)
        while isChatBusy, remaining > 0 {
            let interval = min(pollInterval, remaining)
            do {
                try await switchTimingPolicy.sleep(interval)
            } catch {
                return false
            }
            if Task.isCancelled {
                return false
            }
            remaining -= interval
        }
        return !isChatBusy
    }

    private func remainingSessionSummary() -> String {
        let items = activeSessionSnapshot().items
        guard !items.isEmpty else { return "no reported active sessions" }
        return items.map { $0.formattedCount() }.joined(separator: ", ")
    }

    @MainActor
    func requestWorkspaceSwitch(
        to newWorkspace: WorkspaceModel, saveState: Bool = true, reason: String = "userOrInternal", silent: Bool = false,
        requiresEligibleAgentDestination: Bool = false, agentFolder: DomainWorkspaceAuthorityClient.AgentFolder? = nil
    ) async -> WorkspaceSwitchResult {
        func userVisibleWorkspaceSwitchResult(_ result: WorkspaceSwitchResult, blockingOperationID: UUID? = nil) -> WorkspaceSwitchResult {
            silent ? result : self.userVisibleWorkspaceSwitchResult(result, blockingOperationID: blockingOperationID)
        }
        noteNonStartupWorkspaceActivationRequested()
        if let cancellation = explicitActivationCancellation(for: newWorkspace) {
            return cancellation
        }
        if newWorkspace.isSystemWorkspace {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Legacy system workspace \"\(newWorkspace.name)\" cannot be opened.")
            )
        }
        if let creationResult = await workspaceCreationBarrierResult(workspaceID: newWorkspace.id) {
            return userVisibleWorkspaceSwitchResult(creationResult)
        }
        if let cancellation = explicitActivationCancellation(for: newWorkspace) {
            return cancellation
        }
        let currentBeforeAdmission = workspace(withID: newWorkspace.id)
        if newWorkspace.consolidatedIntoWorkspaceID != nil
            || currentBeforeAdmission?.consolidatedIntoWorkspaceID != nil
        {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Workspace \"\(newWorkspace.name)\" is a consolidated recovery copy. Restore it before opening it.")
            )
        }
        if activeConsolidatedRestoreIDs.contains(newWorkspace.id) {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Workspace \"\(newWorkspace.name)\" is still being restored and cannot be opened yet.")
            )
        }

        let isSuspectIncompleteRestore = authorityIncompleteConsolidatedRestoreIDs.contains(newWorkspace.id)
            || domainWorkspaceRevisionsByID[newWorkspace.id]?.dirtyRevision != nil
        if isSuspectIncompleteRestore {
            let classification = await refreshAuthorityConsolidatedRestoreClassification(
                workspaceID: newWorkspace.id
            )
            if let cancellation = explicitActivationCancellation(for: newWorkspace) {
                return cancellation
            }
            let currentAfterAdmission = workspace(withID: newWorkspace.id)
            let classificationBlocksSwitch = switch classification {
            case .clear:
                false
            case .unowned, .retired, .incomplete(_), .unavailable, .stale:
                true
            }
            if newWorkspace.consolidatedIntoWorkspaceID != nil
                || currentAfterAdmission?.consolidatedIntoWorkspaceID != nil
                || pendingConsolidatedRestoreIDs.contains(newWorkspace.id)
                || classificationBlocksSwitch
            {
                return userVisibleWorkspaceSwitchResult(
                    .blocked("Workspace \"\(newWorkspace.name)\" has not finished restoration and cannot be opened yet.")
                )
            }
        }
        if let concurrentResult = concurrentWorkspaceSwitchResult(requestedWorkspace: newWorkspace) {
            return userVisibleWorkspaceSwitchResult(
                concurrentResult,
                blockingOperationID: activeWorkspaceSwitch?.operationID
            )
        }
        if newWorkspace.id == activeWorkspaceID {
            if requiresEligibleAgentDestination || agentFolder != nil {
                let id = newWorkspace.id
                let confirmed = await agentOpenDestinationIsEligible(newWorkspace, agentFolder: agentFolder) { self.activeWorkspaceID == id && !self.isSwitchingWorkspace }
                if let cancellation = explicitActivationCancellation(for: newWorkspace) { return cancellation }
                return confirmed ? .switched : .blocked("Saved workspace is unavailable.")
            }
            // Benign no-op (launch restore, save-and-exit on the system workspace, MCP
            // switch to the current workspace): stay silent instead of raising the
            // blocked-notice alert reserved for actionable blockages.
            return .blocked("Already on workspace \"\(newWorkspace.name)\".")
        }
        if isRefreshing {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Cannot switch workspaces while refresh is in progress.")
            )
        }
        guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: newWorkspace.id) else {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Workspace \"\(newWorkspace.name)\" is being deleted and cannot be activated.")
            )
        }
        defer { workspaceActivityCoordinator.endActivation(activationLease) }
        #if DEBUG
            await workspaceActivationLeaseDidAcquireHandlerForTesting?(newWorkspace.id)
        #endif
        if let cancellation = explicitActivationCancellation(for: newWorkspace) {
            return cancellation
        }
        guard let operationID = beginWorkspaceSwitchOperation(to: newWorkspace, reason: reason) else {
            let result = concurrentWorkspaceSwitchResult(requestedWorkspace: newWorkspace)
                ?? .blocked("Workspace switch already in progress.")
            return userVisibleWorkspaceSwitchResult(
                result,
                blockingOperationID: activeWorkspaceSwitch?.operationID
            )
        }

        let operationResult = await performRequestedWorkspaceSwitch(
            to: newWorkspace,
            saveState: saveState,
            reason: reason,
            operationID: operationID,
            silent: silent,
            requiresEligibleAgentDestination: requiresEligibleAgentDestination, agentFolder: agentFolder
        )
        let finalResult = await completeWorkspaceSwitchOperation(
            operationID,
            originalResult: operationResult
        )
        return userVisibleWorkspaceSwitchResult(finalResult)
    }

    @MainActor
    func requestExitToEmptyWorkspace(
        saveState: Bool = true,
        reason: String = "userOrInternal",
        silent: Bool = false
    ) async -> WorkspaceSwitchResult {
        func userVisibleWorkspaceSwitchResult(_ result: WorkspaceSwitchResult, blockingOperationID: UUID? = nil) -> WorkspaceSwitchResult {
            silent ? result : self.userVisibleWorkspaceSwitchResult(result, blockingOperationID: blockingOperationID)
        }
        noteNonStartupWorkspaceActivationRequested()
        if let cancellation = explicitActivationCancellation(targetName: Self.emptyWorkspaceDisplayName) {
            return cancellation
        }
        if let concurrentResult = concurrentWorkspaceSwitchResult(
            requestedTargetID: nil,
            requestedTargetName: Self.emptyWorkspaceDisplayName
        ) {
            return userVisibleWorkspaceSwitchResult(
                concurrentResult,
                blockingOperationID: activeWorkspaceSwitch?.operationID
            )
        }
        if activeWorkspaceID == nil {
            return .switched
        }
        if isRefreshing {
            return userVisibleWorkspaceSwitchResult(
                .blocked("Cannot exit workspace while refresh is in progress.")
            )
        }
        guard let operationID = beginWorkspaceSwitchOperation(to: nil, reason: reason) else {
            let result = concurrentWorkspaceSwitchResult(
                requestedTargetID: nil,
                requestedTargetName: Self.emptyWorkspaceDisplayName
            ) ?? .blocked("Workspace switch already in progress.")
            return userVisibleWorkspaceSwitchResult(
                result,
                blockingOperationID: activeWorkspaceSwitch?.operationID
            )
        }

        let operationResult = await performRequestedExitToEmptyWorkspace(
            saveState: saveState,
            reason: reason,
            operationID: operationID,
            silent: silent
        )
        let finalResult = await completeWorkspaceSwitchOperation(
            operationID,
            originalResult: operationResult
        )
        return userVisibleWorkspaceSwitchResult(finalResult)
    }

    private func performRequestedExitToEmptyWorkspace(
        saveState: Bool,
        reason: String,
        operationID: UUID,
        silent: Bool
    ) async -> WorkspaceSwitchResult {
        let activeSessions = activeSessionSnapshot()
        let preservedAgentProvider = agentSwitchSessionProvider.flatMap { provider in
            provider.preservedExecutionHost() == nil ? nil : provider
        }
        let snapshot = WorkspaceSwitchSessionSnapshot(items: activeSessions.items.filter {
            preservedAgentProvider == nil || $0.id != AgentModeWorkspaceSwitchSessionProvider.activityID
        })
        if snapshot.hasActiveSessions {
            guard !silent else { return .blocked("Cannot switch workspaces while sessions are active.") }
            advanceWorkspaceSwitchOperation(operationID, to: .awaitingConfirmation)
            let confirmation = WorkspaceSwitchConfirmation(
                targetWorkspaceName: Self.emptyWorkspaceDisplayName,
                items: snapshot.items,
                preservesActiveAgentExecution: preservedAgentProvider != nil && activeSessions.items.contains {
                    $0.id == AgentModeWorkspaceSwitchSessionProvider.activityID && $0.count > 0
                }
            )
            let approved = await requestSwitchConfirmation(confirmation, operationID: operationID)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspaceName: Self.emptyWorkspaceDisplayName,
                boundary: "confirmation"
            ) {
                return cancellation
            }
            guard approved else {
                return .cancelled(confirmation.cancelMessage)
            }

            advanceWorkspaceSwitchOperation(operationID, to: .cancellingSessions)
            await cancelActiveSessions(excluding: preservedAgentProvider)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspaceName: Self.emptyWorkspaceDisplayName,
                boundary: "session cancellation"
            ) {
                return cancellation
            }

            if isChatBusy {
                advanceWorkspaceSwitchOperation(operationID, to: .waitingForChatIdle)
                let settled = await waitForChatBusyToClear()
                if let cancellation = cancellationResult(
                    operationID: operationID,
                    targetWorkspaceName: Self.emptyWorkspaceDisplayName,
                    boundary: "chat busy settling"
                ) {
                    return cancellation
                }
                guard settled, !isChatBusy else {
                    guard let activeSwitch = activeWorkspaceSwitch,
                          activeSwitch.operationID == operationID
                    else {
                        return .blocked("Workspace switch could not verify chat session cleanup.")
                    }
                    let timeoutSeconds = Double(switchTimingPolicy.chatBusySettleTimeoutNanoseconds) / 1_000_000_000
                    let formattedTimeout = String(format: "%.1f", timeoutSeconds)
                    let message = "Workspace switch to \"\(Self.emptyWorkspaceDisplayName)\" is blocked because isChatBusy remained true for \(formattedTimeout)s after session cancellation; remaining sessions: \(remainingSessionSummary())."
                    let report = blockageReport(
                        requestedTargetID: nil,
                        requestedTargetName: Self.emptyWorkspaceDisplayName,
                        activeSwitch: activeSwitch,
                        messageOverride: message
                    )
                    publishWorkspaceSwitchBlockage(report)
                    return .blocked(report.message)
                }
            }
            advanceWorkspaceSwitchOperation(operationID, to: .preparing)
        }

        return await performExitToEmptyWorkspace(
            saveState: saveState,
            reason: reason,
            operationID: operationID
        )
    }

    func userVisibleWorkspaceSwitchResult(
        _ result: WorkspaceSwitchResult,
        blockingOperationID: UUID? = nil
    ) -> WorkspaceSwitchResult {
        if case let .blocked(message) = result {
            setPendingWorkspaceSwitchBlockedNotice(
                WorkspaceSwitchBlockedNotice(
                    message: message,
                    blockingOperationID: blockingOperationID
                )
            )
        }
        return result
    }

    private func performRequestedWorkspaceSwitch(
        to newWorkspace: WorkspaceModel,
        saveState: Bool,
        reason: String,
        operationID: UUID,
        silent: Bool,
        requiresEligibleAgentDestination: Bool, agentFolder: DomainWorkspaceAuthorityClient.AgentFolder?
    ) async -> WorkspaceSwitchResult {
        let activeSessions = activeSessionSnapshot()
        let preservedAgentProvider = agentSwitchSessionProvider.flatMap { provider in
            provider.preservedExecutionHost() == nil ? nil : provider
        }
        // Only count sessions this switch would end. Deletion still uses the complete snapshot.
        let snapshot = WorkspaceSwitchSessionSnapshot(items: activeSessions.items.filter {
            preservedAgentProvider == nil || $0.id != AgentModeWorkspaceSwitchSessionProvider.activityID
        })
        if snapshot.hasActiveSessions {
            guard !silent else { return .blocked("Cannot switch workspaces while sessions are active.") }
            advanceWorkspaceSwitchOperation(operationID, to: .awaitingConfirmation)
            let confirmation = WorkspaceSwitchConfirmation(
                targetWorkspaceName: newWorkspace.name,
                items: snapshot.items,
                preservesActiveAgentExecution: preservedAgentProvider != nil && activeSessions.items.contains {
                    $0.id == AgentModeWorkspaceSwitchSessionProvider.activityID && $0.count > 0
                }
            )
            let approved = await requestSwitchConfirmation(confirmation, operationID: operationID)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "confirmation"
            ) {
                return cancellation
            }
            guard approved else {
                return .cancelled(confirmation.cancelMessage)
            }

            advanceWorkspaceSwitchOperation(operationID, to: .cancellingSessions)
            await cancelActiveSessions(excluding: preservedAgentProvider)
            if let cancellation = cancellationResult(
                operationID: operationID,
                targetWorkspace: newWorkspace,
                boundary: "session cancellation"
            ) {
                return cancellation
            }

            if isChatBusy {
                advanceWorkspaceSwitchOperation(operationID, to: .waitingForChatIdle)
                let settled = await waitForChatBusyToClear()
                if let cancellation = cancellationResult(
                    operationID: operationID,
                    targetWorkspace: newWorkspace,
                    boundary: "chat busy settling"
                ) {
                    return cancellation
                }
                guard settled, !isChatBusy else {
                    guard let activeSwitch = activeWorkspaceSwitch,
                          activeSwitch.operationID == operationID
                    else {
                        return .blocked("Workspace switch could not verify chat session cleanup.")
                    }
                    let timeoutSeconds = Double(switchTimingPolicy.chatBusySettleTimeoutNanoseconds) / 1_000_000_000
                    let formattedTimeout = String(format: "%.1f", timeoutSeconds)
                    let message = "Workspace switch to \"\(newWorkspace.name)\" is blocked because isChatBusy remained true for \(formattedTimeout)s after session cancellation; remaining sessions: \(remainingSessionSummary())."
                    let report = blockageReport(
                        requestedWorkspace: newWorkspace,
                        activeSwitch: activeSwitch,
                        messageOverride: message
                    )
                    publishWorkspaceSwitchBlockage(report)
                    return .blocked(report.message)
                }
            }
            advanceWorkspaceSwitchOperation(operationID, to: .preparing)
        }

        return await performWorkspaceSwitch(
            to: newWorkspace,
            saveState: saveState,
            reason: reason,
            operationID: operationID,
            requiresEligibleAgentDestination: requiresEligibleAgentDestination, agentFolder: agentFolder
        )
    }

    private func requestSwitchConfirmation(
        _ confirmation: WorkspaceSwitchConfirmation,
        operationID: UUID
    ) async -> Bool {
        guard pendingSwitchConfirmationRequest == nil else { return false }
        return await withTaskCancellationHandler {
            if Task.isCancelled {
                return false
            }
            return await withCheckedContinuation { continuation in
                guard ownsWorkspaceSwitchOperation(operationID), !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                pendingSwitchConfirmationRequest = PendingSwitchConfirmationRequest(
                    operationID: operationID,
                    confirmationID: confirmation.id,
                    continuation: continuation
                )
                setPendingSwitchConfirmation(confirmation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingSwitchConfirmation(
                    operationID: operationID,
                    confirmationID: confirmation.id
                )
            }
        }
    }

    func cancelPendingSwitchConfirmation(
        operationID: UUID,
        confirmationID: UUID
    ) {
        guard let pending = pendingSwitchConfirmationRequest,
              pending.operationID == operationID,
              pending.confirmationID == confirmationID
        else { return }
        pendingSwitchConfirmationRequest = nil
        setPendingSwitchConfirmation(nil)
        pending.continuation.resume(returning: false)
    }

    func resolveSwitchConfirmation(id confirmationID: UUID, allow: Bool) {
        guard let pending = pendingSwitchConfirmationRequest,
              pending.confirmationID == confirmationID
        else { return }
        pendingSwitchConfirmationRequest = nil
        setPendingSwitchConfirmation(nil)
        pending.continuation.resume(returning: allow)
    }

    func dismissWorkspaceSwitchBlockedNotice(id noticeID: UUID) {
        guard pendingWorkspaceSwitchBlockedNotice?.id == noticeID else { return }
        setPendingWorkspaceSwitchBlockedNotice(nil)
    }

    #if DEBUG
        var workspaceSearchReadinessWaiterCountForTesting: Int {
            workspaceSearchReadinessWaiters.count
        }

        func setWorkspaceSwitchPhaseDidChangeHandlerForTesting(
            _ handler: ((WorkspaceSwitchPhase) -> Void)?
        ) {
            workspaceSwitchPhaseDidChangeHandlerForTesting = handler
        }

        func setWorkspaceDeleteWillExecuteHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            workspaceDeleteWillExecuteHandlerForTesting = handler
        }

        func setWorkspaceActivationLeaseDidAcquireHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            workspaceActivationLeaseDidAcquireHandlerForTesting = handler
        }

        /// Runs after authoritative routing reads, including recovery-aware exact-root admission.
        func setWorkspaceRoutingAuthorityDidSnapshotHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            workspaceRoutingAuthorityDidSnapshotHandlerForTesting = handler
        }

        func setPersistentFolderOpenDidSnapshotHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            persistentFolderOpenDidSnapshotHandlerForTesting = handler
        }

        func setWorkspaceSwitchRecoveryWillBeginHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            workspaceSwitchRecoveryWillBeginHandlerForTesting = handler
        }

        var hasEstablishedWorkspaceSelectionForTesting: Bool {
            hasEstablishedWorkspaceSelection
        }

        /// Inserts/removes a manager-owned active restore ID and republishes the normal union.
        func setActiveConsolidatedRestoreProtectionForTesting(_ workspaceID: UUID, isProtected: Bool) {
            if isProtected {
                activeConsolidatedRestoreIDs.insert(workspaceID)
            } else {
                activeConsolidatedRestoreIDs.remove(workspaceID)
            }
            publishPendingConsolidatedRestoreIDs()
        }

        func setWorkspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            workspaceSwitchBeforeActiveWorkspacePublicationHandlerForTesting = handler
        }

        func setWorkspaceSwitchDidFinishHandlerForTesting(
            _ handler: (@MainActor (UUID?) -> Void)?
        ) {
            workspaceSwitchDidFinishHandlerForTesting = handler
        }

        func setWorkspaceSwitchReadinessDidInvalidateHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            workspaceSwitchReadinessDidInvalidateHandlerForTesting = handler
        }

        func setWorkspaceHydrationGenerationDidAdvanceHandlerForTesting(
            _ handler: (@MainActor () -> Void)?
        ) {
            workspaceHydrationGenerationDidAdvanceHandlerForTesting = handler
        }

        /// Fires after `activeWorkspaceID` is published and before root hydration is spawned,
        /// which is the only point where the workspace is "current" while its root catalog is
        /// still empty. Awaitable so a test can hold that window open.
        func setWorkspaceRootHydrationWillSpawnHandlerForTesting(
            _ handler: (@MainActor (UUID) async -> Void)?
        ) {
            workspaceRootHydrationWillSpawnHandlerForTesting = handler
        }

        func setWorkspaceRootCatalogDidCaptureRootsHandlerForTesting(
            _ handler: (@MainActor () async -> Void)?
        ) {
            workspaceRootCatalogDidCaptureRootsHandlerForTesting = handler
        }

        func republishReadyRootCatalogWithNextGenerationForTesting() {
            guard case let .ready(workspaceID, _, catalogGeneration, indexedGeneration, diagnostics) = workspaceSearchReadinessState else {
                preconditionFailure("Expected ready workspace state before advancing its test generation")
            }
            let generation = advanceWorkspaceHydrationGeneration()
            setWorkspaceSearchReadinessState(
                .ready(
                    workspaceID: workspaceID,
                    generation: generation,
                    catalogGeneration: catalogGeneration,
                    indexedGeneration: indexedGeneration,
                    diagnostics: diagnostics
                )
            )
        }

        func hydrateWorkspaceFoldersForTesting(for workspace: WorkspaceModel) async {
            activeWorkspace = workspace
            invalidateRootReconciliation(workspaceID: nil, reason: .staleInvocation)
            let generation = advanceWorkspaceHydrationGeneration()
            await loadWorkspaceFolders(for: workspace, hydrationGeneration: generation)
        }
    #endif

    func awaitWorkspaceSearchReadiness(
        timeout: Duration,
        admission: WorkspaceReadinessAdmission = .searchIndex
    ) async throws -> WorkspaceSearchReadinessTicket {
        try Task.checkCancellation()
        guard let ticket = workspaceSearchReadinessState.ticket else {
            throw WorkspaceSearchReadinessWaitError.unavailable
        }
        if admission.admits(workspaceSearchReadinessState) {
            try validateWorkspaceSearchReadiness(ticket, admission: admission)
            return ticket
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard workspaceSearchReadinessState.ticket == ticket else {
                    continuation.resume(throwing: WorkspaceSearchReadinessWaitError.superseded)
                    return
                }
                if admission.admits(workspaceSearchReadinessState) {
                    do {
                        try validateWorkspaceSearchReadiness(ticket, admission: admission)
                        continuation.resume(returning: ticket)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                    return
                }

                let timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    self?.failWorkspaceSearchReadinessWaiter(
                        waiterID,
                        throwing: WorkspaceSearchReadinessWaitError.timedOut
                    )
                }
                workspaceSearchReadinessWaiters[waiterID] = WorkspaceSearchReadinessWaiter(
                    ticket: ticket,
                    admission: admission,
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
                if Task.isCancelled {
                    failWorkspaceSearchReadinessWaiter(waiterID, throwing: CancellationError())
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failWorkspaceSearchReadinessWaiter(waiterID, throwing: CancellationError())
            }
        }
    }

    func awaitWorkspaceRootCatalogSnapshot(
        workspaceID: UUID,
        timeout: Duration
    ) async throws -> WorkspaceRootCatalogSnapshot {
        try Task.checkCancellation()
        guard activeWorkspaceID == workspaceID,
              activeWorkspace?.id == workspaceID
        else {
            throw WorkspaceRootCatalogSnapshotError.workspaceNotActive
        }

        let ticket: WorkspaceSearchReadinessTicket
        do {
            ticket = try await awaitWorkspaceSearchReadiness(
                timeout: timeout,
                admission: .rootCatalog
            )
        } catch let error as WorkspaceSearchReadinessWaitError {
            switch error {
            case .unavailable:
                throw WorkspaceRootCatalogSnapshotError.readinessUnavailable
            case .timedOut:
                throw WorkspaceRootCatalogSnapshotError.readinessTimedOut
            case .superseded:
                throw WorkspaceRootCatalogSnapshotError.readinessSuperseded
            }
        }
        try Task.checkCancellation()

        guard ticket.workspaceID == workspaceID else {
            throw WorkspaceRootCatalogSnapshotError.missingWorkspaceIdentity
        }
        try validateWorkspaceRootCatalogReadiness(ticket)
        guard let workspace = activeWorkspace,
              workspace.id == workspaceID
        else {
            throw WorkspaceRootCatalogSnapshotError.workspaceNotActive
        }
        let configuredRootPaths = uniqueWorkspaceRootLoadRequests(
            for: Self.loadableRepoPaths(for: workspace)
        ).map(\.canonicalPath)
        let primaryRootRefs = await fileManager.workspaceFileContextStore.rootRefs(scope: .visibleWorkspace)
        try Task.checkCancellation()
        #if DEBUG
            await workspaceRootCatalogDidCaptureRootsHandlerForTesting?()
        #endif
        try Task.checkCancellation()

        try validateWorkspaceRootCatalogReadiness(ticket)
        guard activeWorkspaceID == workspaceID,
              let currentWorkspace = activeWorkspace,
              currentWorkspace.id == workspaceID
        else {
            throw WorkspaceRootCatalogSnapshotError.workspaceNotActive
        }
        let currentConfiguredRootPaths = uniqueWorkspaceRootLoadRequests(
            for: Self.loadableRepoPaths(for: currentWorkspace)
        ).map(\.canonicalPath)
        guard currentConfiguredRootPaths == configuredRootPaths else {
            throw WorkspaceRootCatalogSnapshotError.inconsistentRootProjection
        }

        var rootsByPath: [String: WorkspaceRootRef] = [:]
        for root in primaryRootRefs {
            guard rootsByPath.updateValue(root, forKey: root.standardizedFullPath) == nil else {
                throw WorkspaceRootCatalogSnapshotError.inconsistentRootProjection
            }
        }
        guard rootsByPath.count == configuredRootPaths.count,
              Set(rootsByPath.keys) == Set(configuredRootPaths)
        else {
            throw WorkspaceRootCatalogSnapshotError.inconsistentRootProjection
        }

        let orderedRoots = configuredRootPaths.compactMap { rootsByPath[$0] }
        guard orderedRoots.count == configuredRootPaths.count else {
            throw WorkspaceRootCatalogSnapshotError.inconsistentRootProjection
        }
        try Task.checkCancellation()

        return WorkspaceRootCatalogSnapshot(
            ticket: ticket,
            workspaceID: workspaceID,
            configuredRootPaths: configuredRootPaths,
            primaryRoots: orderedRoots
        )
    }

    private func validateWorkspaceRootCatalogReadiness(
        _ ticket: WorkspaceSearchReadinessTicket
    ) throws {
        do {
            try validateWorkspaceSearchReadiness(ticket, admission: .rootCatalog)
        } catch is WorkspaceSearchReadinessWaitError {
            throw WorkspaceRootCatalogSnapshotError.readinessSuperseded
        }
    }

    nonisolated func validateWorkspaceSearchReadinessSnapshot(
        _ ticket: WorkspaceSearchReadinessTicket
    ) throws {
        guard workspaceSearchReadinessFence.contains(ticket) else {
            throw WorkspaceSearchReadinessWaitError.superseded
        }
    }

    func validateWorkspaceSearchReadiness(
        _ ticket: WorkspaceSearchReadinessTicket,
        admission: WorkspaceReadinessAdmission = .searchIndex
    ) throws {
        guard admission.admits(workspaceSearchReadinessState),
              workspaceSearchReadinessState.ticket == ticket,
              workspaceHydrationGeneration == ticket.generation,
              activeWorkspaceID == ticket.workspaceID
        else {
            throw WorkspaceSearchReadinessWaitError.superseded
        }
    }

    func reconcileWorkspaceSearchReadinessWaiters() {
        for waiterID in Array(workspaceSearchReadinessWaiters.keys) {
            guard let waiter = workspaceSearchReadinessWaiters[waiterID] else { continue }
            guard workspaceSearchReadinessState.ticket == waiter.ticket else {
                failWorkspaceSearchReadinessWaiter(
                    waiterID,
                    throwing: WorkspaceSearchReadinessWaitError.superseded
                )
                continue
            }
            guard waiter.admission.admits(workspaceSearchReadinessState) else { continue }
            do {
                try validateWorkspaceSearchReadiness(waiter.ticket, admission: waiter.admission)
                succeedWorkspaceSearchReadinessWaiter(waiterID, ticket: waiter.ticket)
            } catch {
                failWorkspaceSearchReadinessWaiter(waiterID, throwing: error)
            }
        }
    }

    private func succeedWorkspaceSearchReadinessWaiter(
        _ waiterID: UUID,
        ticket: WorkspaceSearchReadinessTicket
    ) {
        guard let waiter = workspaceSearchReadinessWaiters.removeValue(forKey: waiterID) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: ticket)
    }

    private func failWorkspaceSearchReadinessWaiter(
        _ waiterID: UUID,
        throwing error: any Error
    ) {
        guard let waiter = workspaceSearchReadinessWaiters.removeValue(forKey: waiterID) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(throwing: error)
    }

    @discardableResult
    func reactivateWorkspaceAfterReplacement(
        _ workspace: WorkspaceModel,
        reason: String = "restoredWorkspaceReplacement"
    ) async -> WorkspaceSwitchResult {
        noteNonStartupWorkspaceActivationRequested()
        if let cancellation = explicitActivationCancellation(for: workspace) {
            return cancellation
        }
        guard workspace.id == activeWorkspaceID else {
            return await performDirectWorkspaceSwitch(
                to: workspace,
                saveState: false,
                reason: reason,
                deletionToken: nil
            )
        }
        if let concurrentResult = concurrentWorkspaceSwitchResult(requestedWorkspace: workspace) {
            return concurrentResult
        }
        if isRefreshing {
            return .blocked("Cannot reload the active workspace while refresh is in progress.")
        }
        guard let activationLease = workspaceActivityCoordinator.beginActivation(workspaceID: workspace.id) else {
            return .blocked("Workspace \"\(workspace.name)\" is being deleted and cannot be reloaded.")
        }
        defer { workspaceActivityCoordinator.endActivation(activationLease) }
        #if DEBUG
            await workspaceActivationLeaseDidAcquireHandlerForTesting?(workspace.id)
        #endif
        if let cancellation = explicitActivationCancellation(for: workspace) {
            return cancellation
        }
        guard let operationID = beginWorkspaceSwitchOperation(to: workspace, reason: reason) else {
            return concurrentWorkspaceSwitchResult(requestedWorkspace: workspace)
                ?? .blocked("Workspace reload already in progress.")
        }
        let operationResult = await performWorkspaceSwitch(
            to: workspace,
            saveState: false,
            reason: reason,
            operationID: operationID
        )
        return await completeWorkspaceSwitchOperation(
            operationID,
            originalResult: operationResult
        )
    }
}
