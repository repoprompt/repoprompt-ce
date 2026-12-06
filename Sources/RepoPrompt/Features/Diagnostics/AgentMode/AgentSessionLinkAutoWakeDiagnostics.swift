import OSLog

/// Low-volume, always-on route-refusal diagnostics, called by the auto-wake evaluator.
/// Accepts only a closed gate predicate and the existing attempt phase, never identifiers or content.
enum AgentSessionLinkAutoWakeDiagnostics {
    enum GatePredicate: String {
        case hasLoadedPersistedState, bindingTransitionInProgress, terminalCommitInProgress
        case mcpFollowUpRunPending, selfCompactBlocksNotificationWake, isComposerSubmissionInFlight
        case isPreparingInitialWorktree, isChangingExecutionLocation, pendingInstructions
        case pendingACPSteeringInstructions, pendingClaudeSteeringInstructions, isSettlingACPBackgroundCompaction
        case pendingAskUser, pendingUserInputRequest, pendingApproval, pendingPermissionsRequest
        case pendingMCPElicitationRequest, pendingApplyEditsReview, pendingWorktreeMergeReview
        case runStateIsActive, waitingForUserWithoutContinuation, claudeSizeFailure
    }

    enum WakePolicyOperation: String {
        case automaticUpdates, selectedTargets, routineInterval, periodicIdle, wakeNow, snoozeRead, snoozeMutate
    }

    enum WakePolicyFailureReason: String {
        case uiMissingEndpoint
        case bridgeFrozen
        case bridgeHostMissing
        case bridgeCandidateMissingPreHop
        case bridgeCandidateMissingPostHop
        case bridgeObserverRevalidationFailed
        case bridgeStaleReference
        case managerTerminating
        case writerAbsent
        case writerUnscopedBinding
        case writerBindingTransition
        case writerConflicting
        case missingLinkExecution
        case independentRouteIDMismatch
        case independentActivationNotCurrent
        case runtimeScopeMissing
        case runtimeEndpointMismatch
        case runtimeCommandStaleWriter
        case runtimeCommandRetiring
        case runtimeCommandDeleted
        case runtimeCommandRestorationUnavailable
        case persistedStateNotLoaded
    }

    private static let logger = Logger(subsystem: "com.repoprompt.agents", category: "AutoWake")

    static func routeRefused(predicate: GatePredicate, phase: AgentSessionLinkAutoWakeAttempt.Phase) {
        logger.notice("route_refused predicate=\(predicate.rawValue, privacy: .public) phase=\(String(describing: phase), privacy: .public)")
    }

    static func wakePolicyRefused(
        operation: WakePolicyOperation,
        reason: WakePolicyFailureReason,
        isIndependentHost: Bool? = nil
    ) {
        let hostFlag = isIndependentHost.map { $0 ? "independent" : "legacy" } ?? "unknown"
        logger.notice(
            "wake_policy_refused op=\(operation.rawValue, privacy: .public) reason=\(reason.rawValue, privacy: .public) host=\(hostFlag, privacy: .public)"
        )
    }
}
